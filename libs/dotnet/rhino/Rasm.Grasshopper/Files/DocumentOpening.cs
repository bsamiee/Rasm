using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Interop;
using Grasshopper2.UI.Canvas;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.PlugIns;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DefinitionFragment(ReadOnlyMemory<byte> Content) {
    public Option<FilePath> Origin { get; init; }

    internal Document Decoded() => new(GrasshopperIO.IO.ReadNodeFromByteArray(Content.ToArray(), Origin.Map(static path => path.To()).ValueUnsafe()));
}

public sealed record Grasshopper1Content(string Xml);

public readonly union DefinitionSource(FilePath, Stream, SessionEntry, ClipboardKind, DefinitionFragment, Grasshopper1Content, IO<Document>);

public enum MissingPlugins { Placeholders, Ask, Install, InstallFleeting }

public sealed record Opening {
    public Option<DocumentBag> Bag { get; init; }
    public Option<Document> Parent { get; init; }
    public Seq<Document> Blocking { get; init; }
    public MissingPlugins Missing { get; init; }
    public Option<IProgress<string>> Log { get; init; }
    public bool TrackFiles { get; init; }
    public bool ReportErrors { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentOpening {
    extension(Document) {
        public static IO<Document> Open(DefinitionSource source, Opening? opening = null) {
            Opening options = opening ?? new Opening();
            return (from ready in InstalledPlugins.Reached(LoadState.Plugins)
                    from stored in IO.lift(() => Stored(source))
                    from held in IO.lift(() => stored.Bind(file => Held(options, file))).OnMainThread
                    select (Stored: stored, Held: held))
                .Bind(found => found.Held.Match(Some: static document => IO.pure(document), None: () => Fresh(source, options, found.Stored)));
        }
    }

    extension(DocumentBag bag) {
        public IO<Document> Open(FilePath path, OpenDocumentOptions options = OpenDocumentOptions.Default)
            => IO.lift(() => {
                HashSet<Guid> prior = toHashSet(toSeq(bag.All).Map(static stack => stack.Root.Identity));
                return from opened in Fault.Unless(bag.TryOpenDocument(path.To(), options), RhinoReason.Declined, path)
                       from stack in ((options.HasFlag(OpenDocumentOptions.Detach) ? Option<DocumentStack>.None
                               : Conversions.Present(bag.Index(path.To())).Map(index => bag[index]))
                           || toSeq(bag.All).Find(stack => !prior.Contains(stack.Root.Identity))).ToFin(Fault.Of(RhinoReason.Declined, path))
                       select stack.Head;
            }).OnMainThread;

        public IO<Unit> Return(Document child, bool accept)
            => child.Exclusively((
                from head in IO.lift(() => Fault.Unless(bag.All.Any(stack => stack.Head == child), RhinoReason.Missing, child.Identity))
                from hidden in Scopes.Changed(
                    () => child.Display.Enabled,
                    enabled => ignore((!enabled || child.State is not (DocumentState.Closing or DocumentState.Closed)) && (child.Display.Enabled = enabled)),
                    value: false)
                from popped in IO.lift(() => Fault.Unless(bag.Pop(child, accept), RhinoReason.Declined, child.Identity))
                select unit).Bracket().OnMainThread);
    }

    internal static IO<Unit> Close(Document document)
        => IO.lift(() => {
            document.Display.Enabled = false;
            document.Close();
        }).OnMainThread;

    // --- [SOURCES]

    private static Option<(string Path, Option<SessionEntry> Recovery)> Stored(DefinitionSource source) {
        return source switch {
            FilePath path => Some((path.To(), Option<SessionEntry>.None)),
            SessionEntry { Kind: SessionEntryKind.Named } entry => Named(entry),
            SessionEntry entry => AutoSaved(entry),
            Stream or ClipboardKind or DefinitionFragment or Grasshopper1Content or IO<Document> => None,
        };

        static Option<(string Path, Option<SessionEntry> Recovery)> AutoSaved(SessionEntry entry)
            => Conversions.Present(entry.AutoSavePath).Map(path => (Path: path, Recovery: Some(entry)));

        static Option<(string Path, Option<SessionEntry> Recovery)> Named(SessionEntry entry) {
            Option<(string Path, Option<SessionEntry> Recovery)> original = Conversions.Present(entry.OriginalPath)
                .Map(static path => (Path: path, Recovery: Option<SessionEntry>.None));
            bool wanted = original.Match(
                Some: file => new FileInfo(file.Path) switch {
                    { Exists: false } => true,
                    { LastWriteTimeUtc: var changed } => entry.WasModified && (entry.OriginalLastWriteUtc == default || changed <= entry.OriginalLastWriteUtc.AddSeconds(1)),
                },
                None: static () => true);
            return (wanted ? AutoSaved(entry).Filter(static file => File.Exists(file.Path)) : None) || original;
        }
    }

    private static Option<Document> Held(Opening opening, (string Path, Option<SessionEntry> Recovery) file)
        => (opening.Blocking + opening.Bag.ToSeq().Bind(static bag => toSeq(bag.All).Map(static stack => stack.Root)))
            .Find(document => document.State is not (DocumentState.Closing or DocumentState.Closed)
                && (string.Equals(document.File.Path, file.Path, StringComparison.OrdinalIgnoreCase)
                    || file.Recovery.Exists(entry => entry.Kind is SessionEntryKind.Named
                        && string.Equals(document.File.Path, entry.OriginalPath, StringComparison.OrdinalIgnoreCase))));

    // --- [DOCUMENTS]

    private static IO<Document> Fresh(DefinitionSource source, Opening opening, Option<(string Path, Option<SessionEntry> Recovery)> stored) {
        IO<Document> open = (
            from parent in IO.lift(() => Fault.Unless(opening.Parent.ForAll(ancestor =>
                opening.Bag.Exists(bag => bag.All.Any(stack => stack.Head == ancestor))), RhinoReason.Missing, opening.Parent)).OnMainThread
            from listed in stored.Traverse(file => Supplied(opening, IO.lift(() => PluginRequirements.FromFile(file.Path)))).As()
            from document in Scopes.Acquired(Read(source, opening, stored), Close)
            let recovery = stored.Bind(static file => file.Recovery)
            from named in recovery.Traverse(entry => Renamed(document, entry)).As()
            from migrated in source is Grasshopper1Content { Xml: var xml } ? Migrated(document, xml).OnMainThread : unitIO
            from found in Supplied(opening, document.Requirements())
            from restored in when(opening.Missing is MissingPlugins.Install or MissingPlugins.InstallFleeting,
                IO.lift(() => ignore(document.Methods.RestorePlaceholders(Grasshopper2.Undo.ActionList.Empty))).OnMainThread).As()
            from placed in Placed(opening, document, recovery)
            select document).BracketFail();
        return opening.Bag.IsSome ? open : Scopes.Acquired(open, Close);
    }

    private static IO<Unit> Supplied(Opening opening, IO<PluginRequirements> required) {
        IO<Unit> Restored(bool fleeting)
            => required.Bind(plugins => plugins.Restore(fleeting, opening.Log)).Bind(static reports => IO.lift(reports.Traverse(identity).As())).Map(unit);

        return opening.Missing switch {
            MissingPlugins.Placeholders or MissingPlugins.Ask => unitIO,
            MissingPlugins.Install => Restored(fleeting: false),
            MissingPlugins.InstallFleeting => Restored(fleeting: true),
        };
    }

    private static IO<Document> Read(DefinitionSource source, Opening opening, Option<(string Path, Option<SessionEntry> Recovery)> stored) {
        DocumentIO Reader(bool trackFiles)
            => new(document: null, trackFiles, opening.ReportErrors, retainRoot: false, opening.Missing is MissingPlugins.Ask);

        return source switch {
            FilePath or SessionEntry => IO.lift(stored.ToFin(Fault.Of(RhinoReason.Missing, typeof(SessionEntry)))).Bind(file =>
                IO.lift(() => Try.lift(() => {
                    DocumentIO io = Reader(opening.TrackFiles && file.Recovery.IsNone);
                    return Fault.Unless(io.Open(file.Path), RhinoReason.Unreadable, file.Path).Bind(_ => Conversions.Required(io.Document, subject: file.Path));
                }).Run().MapFail(error => error switch {
                    _ when error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>() => Fault.Of(RhinoReason.Missing, file.Path, inner: error),
                    { IsExceptional: true } => Fault.Of(RhinoReason.Unreadable, file.Path, inner: error),
                    _ => error,
                }))).OnMainThread,
            ClipboardKind kind => IO.lift(() => Conversions.Known(kind).Bind(known => Fault.Unless(known is not ClipboardKind.Instance, RhinoReason.Unsupported, known)).Bind(_ => {
                DocumentIO io = Reader(trackFiles: false);
                return Fault.Unless(io.Paste(kind), RhinoReason.Missing, kind).Bind(_ => Conversions.Required(io.Document, subject: kind));
            })).OnMainThread,
            Stream stream => (
                from buffer in use(static () => new MemoryStream())
                from copied in IO.liftAsync(environment => stream.CopyToAsync(buffer, environment.Token).ToUnit())
                select new DefinitionFragment(buffer.ToArray())).Bracket().Bind(Decoded),
            DefinitionFragment fragment => Decoded(fragment),
            Grasshopper1Content => IO.lift(Document.NewInactiveDocument).OnMainThread,
            IO<Document> made => made.OnMainThread,
        };

        static IO<Document> Decoded(DefinitionFragment fragment)
            => IO.lift(() => Try.lift(fragment.Decoded).Run().MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(DefinitionFragment), inner: error))).OnMainThread;
    }

    private static IO<Unit> Renamed(Document document, SessionEntry entry)
        => IO.lift(() => {
            document.File.Path = entry.Kind switch {
                SessionEntryKind.Named => entry.OriginalPath,
                SessionEntryKind.Unnamed => null,
            };
            document.File.FileOverwriteWarning = null;
            document.Modify();
        }).OnMainThread;

    private static IO<Unit> Migrated(Document document, string xml)
        => from host in IO.lift(() => Conversions.Required(Grasshopper1.Instance, subject: nameof(Grasshopper1)))
           from members in Calls.Many(() => host.CreateAndMigrate(xml, PointF.Empty))
           from added in members.IterM(member => IO.lift(() => Fault.Unless(document.Objects.Add(member), RhinoReason.Declined, member.InstanceId)))
           select unit;

    private static IO<Unit> Placed(Opening opening, Document document, Option<SessionEntry> recovered) {
        IO<Unit> Push(DocumentBag bag)
            => (Scopes.Released(IO.lift(() => Fault.Unless(
                    bag.Index(document) < 0 || bag.Pop(document, accept: false), RhinoReason.Declined, document.Identity)))
                >> IO.lift(() => Fault.Unless(bag.Push(document, opening.Parent.ValueUnsafe()) && bag.Current == document,
                    RhinoReason.Declined, document.Identity))).BracketFail().OnMainThread;

        IO<Unit> place = opening.Bag.Traverse(Push).As().Map(unit);
        return recovered.Filter(entry => opening.Bag.IsSome && entry.Kind is SessionEntryKind.Unnamed).Match(
            Some: entry => (
                from destination in IO.lift(() => Conversions.Required(document.File.AutoSaveFilePath, subject: entry.Identity))
                from moved in when(!string.Equals(destination, entry.AutoSavePath, StringComparison.Ordinal),
                    Scopes.Acquired(IO.lift(() => File.Move(entry.AutoSavePath, destination)),
                        _ => IO.lift(() => File.Move(destination, entry.AutoSavePath)))).As()
                from placed in place
                select unit).BracketFail().OnMainThread.Uninterrupted,
            None: () => place);
    }
}
