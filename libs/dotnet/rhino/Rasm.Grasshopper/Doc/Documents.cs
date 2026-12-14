using System.Collections.Generic;
using System.Security;
using Grasshopper2.Components.Standard;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.UI.Canvas;
using GrasshopperIO.DataBase;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Doc;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Solutions {

    // --- [EXECUTION]

    public static IO<Solution> Run(Document document, SolutionMode mode)
        => (from source in use(static env => CancellationTokenSource.CreateLinkedTokenSource(env.Token))
            from token in cancelToken
            from fault in atomIO(Option<Error>.None)
            from watched in Subscriptions.On<SolutionExceptionEventArgs>(h => document.Solution.SolutionFaulted += h, h => document.Solution.SolutionFaulted -= h).Observe(args =>
                fault.Swap(held => args.Solution.Token == source.Token ? Some(Error.New(args.Exception)) : held))
            from solution in document.State is DocumentState.Inert
                ? IO.lift(() => document.Solution.StartWait(source, mode))
                : IO.liftAsync(() => document.Solution.Start(source, mode))
                    .Catch(static error => error.Is(Errors.Cancelled), _ => IO.fail<Solution>(Cancellation(nameof(SolutionServer.Start), token)))
            from owned in IO.lift(Fault.Unless(solution.Token == source.Token, RhinoReason.Taken, solution.Id))
            from finished in IO.lift(() => Finished(document, solution, fault.Value, token))
            select finished).Bracket();

    public static IO<T> Paused<T>(Seq<Document> documents, IO<T> body)
        => (from prior in use(static () => SolutionServer.EnableSolutions, prior =>
                IO.lift(() => { SolutionServer.EnableSolutions = prior; })
                >> when(prior, IO.lift(() => documents.Iter(static document => _ = document.Solution.Start()))).As())
            from paused in IO.lift(() => {
                SolutionServer.EnableSolutions = false;
                documents.Iter(static document => document.Solution.Stop());
            })
            from value in body
            select value).Bracket();

    private static Error Cancellation(string subject, CancellationToken token)
        => token.IsCancellationRequested ? Errors.Cancelled : Fault.Of(SolutionServer.EnableSolutions ? RhinoReason.Taken : RhinoReason.Declined, subject);

    private static Fin<Solution> Finished(Document document, Solution solution, Option<Error> fault, CancellationToken token)
        => solution.Phase is SolutionPhase.Cancelled && (token.IsCancellationRequested || fault.IsNone)
            ? Cancellation(solution.Id.ToString(), token)
            : (solution.Phase, Errors: fault.ToSeq() + toSeq(
                from member in document.Objects.Forwards
                where member.State?.RelevantId == solution.Id
                from message in member.IterateOverAllMessages()
                where message.Level is MessageLevel.Error
                select (Error)Fault.Of(RhinoReason.Unfinished, (Conversions.Present(member.DisplayName).IfNone(member.Nomen.Name), message.Text),
                    inner: Conversions.Present(message.Info).Map(static info => Error.New(info)))).Strict()) switch {
                        (SolutionPhase.Completed, { IsEmpty: true }) => solution,
                        (var phase, var errors) => Fault.Of(RhinoReason.Unfinished, (solution.Id, phase), inner: errors.IsEmpty ? None : Some(Error.Many(errors))),
                    };
}

public static class DocumentFiles {

    // --- [FILES]

    public static IO<Document> Load(string path, bool resolvePlugins = true, bool trackFiles = false, Seq<Document> blocking = default)
        => (from held in atomIO(Option<Document>.None)
            from opened in IO.lift(() => {
                DocumentIO io = new(document: null, trackFiles, reportErrors: false, retainRoot: false, resolvePlugins);
                return io.Open(path, blocking, found => held.Swap(_ => Some(found))) ? Optional(io.Document) : None;
            })
            from document in IO.lift((opened | held.Value).ToFin(Fault.Of(RhinoReason.Unreadable, path)))
            select document)
        | @catch(static error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>(), error => IO.fail<Document>(Fault.Of(RhinoReason.Missing, path, inner: error)))
        | @catch(
            static error => error.HasException<UnauthorizedAccessException>() || error.HasException<SecurityException>() || error.HasException<IOException>() || error.HasException<InvalidDataException>(),
            error => IO.fail<Document>(Fault.Of(RhinoReason.Unreadable, path, inner: error)));

    private static IO<Option<Document>> Held(DocumentBag bag, string path)
        => IO.lift(() => toSeq(bag.All).Map(static stack => stack.Root).Find(root => Same(root.File.Path, path)));

    private static bool Same(string? held, string path)
        => string.Equals(held, path, StringComparison.Ordinal)
            || (string.Equals(held, path, StringComparison.OrdinalIgnoreCase) && (File.Exists(held), File.Exists(path)) switch {
                (true, true) => new FileInfo(path) is { Name: var name, Directory: { } folder }
                    && !folder.EnumerateFiles().Where(file => string.Equals(file.Name, name, StringComparison.OrdinalIgnoreCase)).Skip(1).Any(),
                var (first, second) => first == second,
            });

    public static IO<Document> Open(DocumentBag bag, string path)
        => from held in Held(bag, path)
           from document in held.Match(Some: IO.pure, None: () => Load(path, trackFiles: true))
           from pushed in IO.lift(() => ignore(bag.Push(document)))
           select document;

    public static IO<Seq<SessionEntry>> Recoverable
        => IO.lift(static () => Optional(SessionFile.TryLoad()).ToSeq()
            .Bind(static record => toSeq(record.Entries))
            .Filter(static entry => entry is { WasModified: true } and not { Kind: SessionEntryKind.Unnamed, ParentEntryIndex: >= 0 } && File.Exists(entry.AutoSavePath))
            .Strict());

    public static IO<Document> Recover(DocumentBag bag, SessionEntry entry)
        => from held in entry.Kind is SessionEntryKind.Named ? Held(bag, entry.OriginalPath) : IO.pure(Option<Document>.None)
           from changed in IO.lift(() => entry.Kind is SessionEntryKind.Named && entry.OriginalLastWriteUtc != default && File.Exists(entry.OriginalPath)
               && File.GetLastWriteTimeUtc(entry.OriginalPath) > entry.OriginalLastWriteUtc.AddSeconds(1))
           from document in held.Match(Some: IO.pure, None: () => changed ? Load(entry.OriginalPath, trackFiles: true) : Load(entry.AutoSavePath).Bind(IO<Document> (Document recovered) =>
               IO.lift(Document () => {
                   recovered.File.Path = entry.Kind is SessionEntryKind.Named ? entry.OriginalPath : null;
                   recovered.File.FileOverwriteWarning = null;
                   recovered.Modify();
                   return recovered;
               }).Catch(error => IO.lift(recovered.Close) >> IO.fail<Document>(error)).As()))
           from pushed in unless(held.IsSome, IO.lift(() => ignore(bag.Push(document)))).As()
           select document;

    // --- [NODES]

    public static IO<byte[]> Store(Document document, FileContents contents)
        => from node in IO.lift(static () => Node.Create("Document"))
           from stored in IO.lift(() => document.Store(node, contents))
           from bytes in IO.lift(() => GrasshopperIO.IO.WriteNodeToByteArray(node, pathHint: null))
           select bytes;

    public static IO<Document> Read(byte[] bytes)
        => IO.lift(() => new Document(GrasshopperIO.IO.ReadNodeFromByteArray(bytes, pathHint: null)));

    // --- [RELEASE]

    public static IO<Unit> Pop(DocumentBag bag, Document document, bool accept)
        => from head in IO.lift(() => Fault.Unless(bag.All.Any(stack => stack.Head == document), RhinoReason.Missing, document))
           from hidden in IO.lift(() => { document.Display.Enabled = false; })
           from popped in IO.lift(() => Fault.Unless(bag.Pop(document, accept), RhinoReason.Missing, document))
           select unit;

    // --- [PROGRAMS]

    public static IO<Map<string, ITree>> Evaluate(Document document, Map<string, ITree> inputs)
        => (from inner in use(() => GrasshopperIO.IO.Duplicate(document), static held => held.Close())
            from host in use(static () => Document.NewInertDocument(), static held => held.Close())
            from cluster in DocumentEdits.Add(host, new Cluster { InnerDocument = inner, RelayMessages = true })
            from boundary in IO.lift(() => {
                cluster.EnsureMaps(out Listen[] listens, out Shout[] shouts);
                return (Conversions.Unique(Paired(listens, cluster.Parameters.Input), static port => port.Name, StringComparer.Ordinal),
                        Conversions.Unique(Paired(shouts, cluster.Parameters.Output), static port => port.Name, StringComparer.Ordinal))
                    .Apply(static (inputs, outputs) => (Inputs: toHashMap(inputs), Outputs: outputs)).As();

                static Seq<(string Name, IParameter Parameter)> Paired(IEnumerable<IDocumentObject?> members, Func<int, IParameter> parameter)
                    => toSeq(members).Map(static (member, index) => (Member: Optional(member), Index: index)).Choose(slot => slot.Member.Map(found => (found.UserName, parameter(slot.Index)))).Strict();
            })
            from fed in IO.lift(inputs.ToSeq()
                .Traverse(input => boundary.Inputs.Find(input.Key).ToFin(Fault.Of(RhinoReason.Missing, input.Key)).Map(parameter => (Parameter: parameter, Tree: input.Value)))
                .As())
            from assigned in IO.lift(() => fed.Iter(static input => input.Parameter.PersistentDataWeak = input.Tree))
            from solved in Solutions.Run(host, SolutionMode.Headless)
            select toMap(boundary.Outputs.Choose(static output => Optional(output.Parameter.State?.Data?.Tree()).Map(tree => (output.Name, tree)))))
        .Bracket();
}
