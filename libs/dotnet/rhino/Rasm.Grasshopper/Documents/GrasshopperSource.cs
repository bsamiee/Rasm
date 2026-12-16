using System.Security;
using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Framework;
using Grasshopper2.Interop;
using Grasshopper2.UI.Canvas;
using GrasshopperIO.DataBase;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Opening {
    public Option<DocumentBag> Bag { get; init; }
    public bool ResolvePlugins { get; init; }
    public bool RestorePlugins { get; init; }
    public bool TrackFiles { get; init; }
    public bool ReportErrors { get; init; }
    public Seq<Document> Blocking { get; init; }
}

public closed record GrasshopperSource {
    public sealed record Empty : GrasshopperSource;

    public sealed record File(FilePath Path) : GrasshopperSource;

    public sealed record Content(Stream Stream) : GrasshopperSource;

    public sealed record Recovered(SessionEntry Entry) : GrasshopperSource {
        internal bool Original
            => Entry is { Kind: SessionEntryKind.Named, OriginalLastWriteUtc: var written } && written != default
                && new FileInfo(Entry.OriginalPath) is { Exists: true, LastWriteTimeUtc: var changed } && changed > written.AddSeconds(1);

        internal IO<(Document Document, bool Held)> Reopened(Opening opening)
            => Original switch {
                true => Opened(Entry.OriginalPath, opening with { TrackFiles = true }),
                false => Opened(Entry.AutoSavePath, opening with { TrackFiles = false }).Bind(autoSaved => autoSaved.Held switch {
                    true => IO.pure(autoSaved),
                    false => Relocated(autoSaved.Document, Entry).Map(_ => autoSaved),
                }),
            };
    }

    public sealed record Clipboard(ClipboardKind Kind) : GrasshopperSource;

    public sealed record Migrated(string Xml) : GrasshopperSource;

    // --- [FILES]

    internal Option<string> Stored
        => this switch {
            File { Path: var path } => path.To(),
            Recovered { Entry: var entry } recovered => recovered.Original ? entry.OriginalPath : entry.AutoSavePath,
            Empty or Content or Clipboard or Migrated => None,
        };

    // --- [OPENING]

    public IO<Document> Open(Opening opening)
        => from ready in Readiness.Reached(LoadState.Plugins)
           let stored = Stored
           from early in when(opening.RestorePlugins && stored.IsSome, Revived(PluginRestore.Required(this))).As()
           from read in Read(opening)
           from late in when(opening.RestorePlugins && stored.IsNone && !read.Held,
               Revived(PluginRestore.Required(read.Document)) >> IO.lift(() => ignore(read.Document.Methods.RestorePlaceholders(Grasshopper2.Undo.ActionList.Empty)))).As()
           from document in read.Held
               ? IO.pure(read.Document)
               : opening.Bag.Match(
                   Some: bag => Products.Accepted(() => bag.Push(read.Document)).Map(_ => read.Document),
                   None: () => use(() => read.Document, static held => held.Close()))
           select document;

    private IO<(Document Document, bool Held)> Read(Opening opening)
        => this switch {
            Empty => IO.lift(static () => (Document: Document.NewInactiveDocument(), Held: false)),
            File { Path: var path } => Opened(path.To(), opening),
            Content { Stream: var stream } => (
                from copy in use(static () => new MemoryStream())
                from copied in IO.liftAsync(environment => stream.CopyToAsync(copy, environment.Token).ToUnit())
                from document in IO.lift(() => new Document(GrasshopperIO.IO.ReadNodeFromByteArray(copy.ToArray(), pathHint: null)))
                select (Document: document, Held: false)).Bracket(),
            Recovered { Entry: var entry } recovered =>
                IO.lift(() => opening.Bag
                    .Filter(_ => entry.Kind is SessionEntryKind.Named)
                    .Bind(bag => Conversions.Present(bag.Index(entry.OriginalPath)).Map(index => bag[index].Root)))
                    .Bind(held => held.Match(Some: static document => IO.pure((Document: document, Held: true)), None: () => recovered.Reopened(opening))),
            Clipboard { Kind: var kind } => IO.lift(() =>
                new DocumentIO(document: null, trackFiles: false, opening.ReportErrors, retainRoot: false, opening.ResolvePlugins) is var io && io.Paste(kind)
                    ? Conversions.Required(io.Document, subject: kind).Map(static document => (Document: document, Held: false))
                    : Fault.Of(RhinoReason.Missing, kind)),
            Migrated { Xml: var xml } =>
                from host in IO.lift(() => Conversions.Required(Grasshopper1.Instance, subject: nameof(Migrated)))
                from migrated in Products.Many(() => host.CreateAndMigrate(xml, PointF.Empty))
                from document in IO.lift(static () => Document.NewInactiveDocument())
                from added in IO.lift(() => Fault.Unless(migrated.ForAll(document.Objects.Add), RhinoReason.Declined, nameof(Migrated)))
                    | @catch(error => IO.lift(document.Close) >> IO.fail<Unit>(error))
                select (Document: document, Held: false),
        };

    public static IO<Seq<SessionEntry>> Recoverable
        => IO.lift(static () => Optional(SessionFile.TryLoad()).ToSeq()
            .Bind(static record => toSeq(record.Entries))
            .Filter(static entry => entry is { WasModified: true } and not { Kind: SessionEntryKind.Unnamed, ParentEntryIndex: >= 0 } && new FileInfo(entry.AutoSavePath).Exists)
            .Strict());

    private static IO<Unit> Revived(IO<PluginRequirements> required)
        => required.Bind(static requirements => PluginRestore.Restore(requirements, fleeting: true)).Map(static _ => unit);

    private static IO<Unit> Relocated(Document document, SessionEntry entry)
        => (from placed in IO.lift(() => {
                document.File.Path = entry.Kind switch {
                    SessionEntryKind.Named => entry.OriginalPath,
                    SessionEntryKind.Unnamed => null,
                };
                document.File.FileOverwriteWarning = null;
                document.Modify();
            })
            from continued in entry.Kind switch {
                SessionEntryKind.Named => unitIO,
                SessionEntryKind.Unnamed => IO.lift(() => Conversions.Required(document.File.AutoSaveFilePath, subject: entry.Identity))
                    .Bind(path => IO.lift(() => System.IO.File.Move(entry.AutoSavePath, path, overwrite: true))),
            }
            select unit)
        | @catch(error => IO.lift(document.Close) >> IO.fail<Unit>(error));

    private static IO<(Document Document, bool Held)> Opened(string path, Opening opening)
        => (from held in atomIO(Option<Document>.None)
            from opened in IO.lift(() =>
                new DocumentIO(document: null, opening.TrackFiles, opening.ReportErrors, retainRoot: false, opening.ResolvePlugins) is var io
                && io.Open(path, opening.Blocking + opening.Bag.ToSeq().Bind(static bag => toSeq(bag.All).Map(static stack => stack.Root)), found => held.Swap(_ => Some(found)))
                    ? Optional(io.Document)
                    : None)
            from document in IO.lift((held.Value.Map(static found => (Document: found, Held: true)) | opened.Map(static fresh => (Document: fresh, Held: false)))
                .ToFin(Fault.Of(RhinoReason.Unreadable, path)))
            select document)
        | @catch(
            static error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>(),
            error => IO.fail<(Document Document, bool Held)>(Fault.Of(RhinoReason.Missing, path, inner: error)))
        | @catch(
            static error => error.HasException<UnauthorizedAccessException>() || error.HasException<SecurityException>() || error.HasException<IOException>()
                || error.HasException<InvalidDataException>(),
            error => IO.fail<(Document Document, bool Held)>(Fault.Of(RhinoReason.Unreadable, path, inner: error)));
}

public closed record GrasshopperTarget {
    public sealed record File(FilePath Path) : GrasshopperTarget;

    public sealed record Copy(FilePath Path) : GrasshopperTarget {
        public BackupMethod Backup { get; init; } = BackupMethod.Default;
        public Option<string> Stamp { get; init; }
    }

    public sealed record Content(Stream Stream) : GrasshopperTarget;

    public sealed record Clipboard(ObjectQuery Objects, ClipboardKind Kind) : GrasshopperTarget;

    public sealed record Parent(DocumentBag Bag, bool Accept = true) : GrasshopperTarget;

    // --- [WRITING]

    public IO<Unit> Write(Document document, FileContents contents)
        => this switch {
            File { Path: var path } => IO.lift(() => Fault.Unless(new DocumentIO(document, trackFiles: false, reportErrors: false).Save(path.To(), contents), RhinoReason.Unwritable, path)),
            Copy { Path: var path } copy => IO.lift(() => Fault.Unless(
                new DocumentIO(document, trackFiles: false, reportErrors: false).SaveCopy(path.To(), contents, copy.Backup, copy.Stamp.ValueUnsafe()), RhinoReason.Unwritable, path)),
            Content { Stream: var stream } =>
                from node in IO.lift(static () => Node.Create("Document"))
                from stored in IO.lift(() => document.Store(node, contents))
                from written in IO.liftAsync(environment => stream.WriteAsync(GrasshopperIO.IO.WriteNodeToByteArray(node, pathHint: null), environment.Token).AsTask().ToUnit())
                select unit,
            Clipboard { Objects: var objects, Kind: var kind } => (
                from prior in IO.lift(() => new ObjectQuery.Ids(toSeq(document.Objects.SelectedObjects).Map(static member => member.InstanceId).Strict()))
                from restored in Products.Released(prior.Select(document, SelectionMode.Promote).Map(static _ => unit))
                from selected in objects.Select(document, SelectionMode.Promote)
                from copied in Products.Accepted(() => new DocumentIO(document, trackFiles: false, reportErrors: false).Copy(kind))
                select unit).Bracket(),
            Parent { Bag: var bag, Accept: var accept } =>
                from head in IO.lift(() => Fault.Unless(bag.All.Any(stack => stack.Head == document), RhinoReason.Missing, document))
                from hidden in IO.lift(() => { document.Display.Enabled = false; })
                from popped in IO.lift(() => Fault.Unless(bag.Pop(document, accept), RhinoReason.Missing, document))
                select unit,
        };
}
