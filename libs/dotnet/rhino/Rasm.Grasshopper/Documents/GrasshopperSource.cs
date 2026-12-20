using System.Security;
using System.Text;
using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Framework;
using Grasshopper2.Interop;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI.Canvas;
using GrasshopperIO.DataBase;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Documents;

public sealed record Opening {
    public Option<DocumentBag> Bag { get; init; }
    public Option<Document> Parent { get; init; }
    public bool ResolvePlugins { get; init; }
    public Option<Installation> RestorePlugins { get; init; }
    public Option<IProgress<string>> Log { get; init; }
    public bool TrackFiles { get; init; }
    public bool ReportErrors { get; init; }
    public Seq<Document> Blocking { get; init; }

    internal IO<Unit> Restore(IO<PluginRequirements> required)
        => RestorePlugins.Traverse(installation => required
                .Bind(plugins => PluginRestore.Restore(plugins, installation, Log))
                .Bind(static reports => IO.lift(PluginRestore.Settled(reports))))
            .As().Map(unit);
}

public closed record GrasshopperSource {
    public sealed record Empty : GrasshopperSource;

    public sealed record OnDisk(FilePath Path) : GrasshopperSource;

    public sealed record Content(Stream Stream) : GrasshopperSource;

    public sealed record Fragment : GrasshopperSource {
        private readonly byte[] _bytes;
        private readonly string? _pathHint;

        internal Fragment(byte[] bytes, string? pathHint) => (_bytes, _pathHint) = (bytes, pathHint);

        public IO<Unit> Write(Stream destination) => IO.liftAsync(environment => destination.WriteAsync(_bytes.AsMemory(), environment.Token).AsTask().ToUnit());

        internal Document Decode() => new(GrasshopperIO.IO.ReadNodeFromByteArray(_bytes, _pathHint));
    }

    public sealed record Recovered(SessionEntry Entry) : GrasshopperSource;

    public sealed record Clipboard(ClipboardKind Kind) : GrasshopperSource;

    public sealed record Migrated(string Xml) : GrasshopperSource;

    public static IO<Fragment> Capture(Document document, ObjectQuery objects)
        => DocumentEdit.Exclusive(document, IO.lift(Fin<Fragment> () => {
            Seq<IDocumentObject> roots = objects.Find(document).Map(static member => member.FoundingObject).Distinct().Strict();
            Seq<IDocumentObject> descendants = Reachability.From(roots,
                static members => members.Bind(static member => member is GroupObject group ? toSeq(group.Content) : []));
            HashSet<Guid> selected = toHashSet((roots + descendants).Map(static member => member.InstanceId));
            return Fault.Unless(!selected.IsEmpty, RhinoReason.Missing, objects).Map(_ => {
                Node root = Node.Create(nameof(Document));
                document.Objects.Store(root.CreateWriter(nameof(Document.Objects)), member => selected.Contains(member.InstanceId));
                string? pathHint = document.File.Path;
                return new Fragment(GrasshopperIO.IO.WriteNodeToByteArray(root, pathHint), pathHint);
            });
        }).OnMainThread);

    public static IO<Seq<SessionEntry>> Recoverable
        => IO.lift(static () => Optional(SessionFile.TryLoad()).ToSeq()
            .Bind(static record => toSeq(record.Entries))
            .Filter(static entry => entry is { WasModified: true } and not { Kind: SessionEntryKind.Unnamed, ParentEntryIndex: >= 0 } && File.Exists(entry.AutoSavePath))
            .Strict());

    public static IO<Option<Bitmap>> ViewportThumbnail(FilePath path)
        => Scopes.Acquired(IO.lift(() => Fault.Unless(File.Exists(path.To()), RhinoReason.Missing, path)
            .Map(_ => Optional(DocumentIO.TryHarvestViewportThumbnail(path.To())))).OnMainThread);

    public static IO<Option<Bitmap>> CanvasThumbnail(FilePath path)
        => Scopes.Acquired(IO.lift(() => Fault.Unless(File.Exists(path.To()), RhinoReason.Missing, path)
            .Map(_ => Optional(DocumentIO.TryHarvestCanvasThumbnail(path.To())))).OnMainThread);

    public static IO<Seq<string>> Scribbles(FilePath path)
        => IO.lift(() => Fault.Unless(File.Exists(path.To()), RhinoReason.Missing, path)
            .Map(_ => Conversions.Rows(DocumentIO.FindScribbleTexts(path.To()))));

    internal static IO<Unit> Close(Document document)
        => IO.lift(() => {
            document.Display.Enabled = false;
            document.Close();
        }).OnMainThread;

    internal static bool IoFailure(Error error)
        => error.HasException<UnauthorizedAccessException>() || error.HasException<SecurityException>()
            || error.HasException<IOException>() || error.HasException<InvalidDataException>();

    internal IO<Option<(string Path, Option<SessionEntry> Recovery)>> Stored()
        => IO.lift<Option<(string Path, Option<SessionEntry> Recovery)>>(() => this switch {
            OnDisk { Path: var path } => Some((path.To(), Option<SessionEntry>.None)),
            Recovered { Entry: { Kind: SessionEntryKind.Named } entry } => entry switch {
                { WasModified: false } => Conversions.Present(entry.OriginalPath).Map(static path => (path, Option<SessionEntry>.None)),
                { OriginalLastWriteUtc: var written } when written != default
                    && Conversions.Present(entry.OriginalPath).Exists(path => new FileInfo(path) is { Exists: true, LastWriteTimeUtc: var changed } && changed > written.AddSeconds(1))
                    => Some((entry.OriginalPath, Option<SessionEntry>.None)),
                _ when Conversions.Present(entry.AutoSavePath).Exists(File.Exists)
                    => Some((entry.AutoSavePath, Some(entry))),
                _ => Conversions.Present(entry.OriginalPath).Map(static path => (path, Option<SessionEntry>.None)),
            },
            Recovered { Entry: var entry } => Conversions.Present(entry.AutoSavePath).Map(path => (path, Some(entry))),
            Empty or Content or Fragment or Clipboard or Migrated => None,
        });

    private static IO<Unit> Restored(Document document, SessionEntry entry)
        => IO.lift(() => {
            document.File.Path = entry.Kind switch {
                SessionEntryKind.Named => entry.OriginalPath,
                SessionEntryKind.Unnamed => null,
            };
            document.File.FileOverwriteWarning = null;
            document.Modify();
        });

    private static IO<Unit> Placed(Opening opening, Document document, Option<SessionEntry> recovered) {
        IO<Unit> Push(DocumentBag bag)
            => (IO.lift(() => Fault.Unless(
                    bag.Push(document, opening.Parent.ValueUnsafe()) && bag.Current == document, RhinoReason.Declined, document.Identity))
                | @catch(error => IO.lift(() => Fault.Unless(bag.Index(document) < 0 || bag.Pop(document, accept: false), RhinoReason.Declined, document.Identity))
                    .MapFail(rollback => Error.Many(error, rollback))
                    .Bind(_ => IO.fail<Unit>(error)))).OnMainThread;

        IO<Unit> place = opening.Bag.Traverse(Push).As().Map(unit);
        return recovered.Filter(entry => opening.Bag.IsSome && entry.Kind is SessionEntryKind.Unnamed).Match(
            Some: entry => (
                from destination in IO.lift(() => Conversions.Required(document.File.AutoSaveFilePath, subject: entry.Identity))
                from placed in string.Equals(destination, entry.AutoSavePath, StringComparison.Ordinal)
                    ? place
                    : IO.lift(() => File.Move(entry.AutoSavePath, destination)) >>
                        (place | @catch(error => IO.lift(() => File.Move(destination, entry.AutoSavePath))
                            .MapFail(rollback => Error.Many(error, rollback))
                            .Bind(_ => IO.fail<Unit>(error))))
                select unit).OnMainThread.Uninterrupted,
            None: () => place);
    }

    public IO<Document> Open(Opening opening)
        => from ready in Readiness.Reached(LoadState.Plugins)
           from stored in Stored()
           from held in IO.lift(() => stored.Bind(file => (opening.Blocking + opening.Bag.ToSeq().Bind(static bag => toSeq(bag.All).Map(static stack => stack.Root)))
               .Find(document => document.State is not (DocumentState.Closing or DocumentState.Closed)
                   && (string.Equals(document.File.Path, file.Path, StringComparison.OrdinalIgnoreCase)
                       || file.Recovery.Exists(entry => entry.Kind is SessionEntryKind.Named && string.Equals(document.File.Path, entry.OriginalPath, StringComparison.OrdinalIgnoreCase)))))).OnMainThread
           from result in held.Match(
               Some: static document => IO.pure(document),
               None: () => Fresh(opening, stored))
           select result;

    private IO<Document> Fresh(Opening opening, Option<(string Path, Option<SessionEntry> Recovery)> stored) {
        IO<Document> open = (
            from parent in IO.lift(() => Fault.Unless(opening.Parent.ForAll(ancestor =>
                opening.Bag.Exists(bag => bag.All.Any(stack => stack.Head == ancestor))), RhinoReason.Missing, opening.Parent)).OnMainThread
            from requirements in stored.Filter(_ => opening.RestorePlugins.IsSome)
                .Traverse(static file => IO.lift(() => PluginRequirements.FromFile(file.Path))).As()
                .Map(static found => found.Filter(static plugins => plugins.Count > 0))
            from early in requirements.Traverse(plugins => opening.Restore(IO.pure(plugins))).As()
            from document in Scopes.Acquired(Read(opening, stored), Close)
            let recovery = stored.Bind(static file => file.Recovery)
            from restored in recovery.Traverse(entry => Restored(document, entry)).As()
            from migrated in this is Migrated { Xml: var xml } ? Migrate(document, xml) : unitIO
            from late in when(requirements.IsNone && opening.RestorePlugins.IsSome,
                opening.Restore(PluginRestore.Required(document))
                    >> IO.lift(() => ignore(document.Methods.RestorePlaceholders(Grasshopper2.Undo.ActionList.Empty))).OnMainThread).As()
            from placed in Placed(opening, document, recovery)
            select document).BracketFail();
        return opening.Bag.IsSome ? open : Scopes.Acquired(open, Close);
    }

    private static IO<Unit> Migrate(Document document, string xml)
        => from host in IO.lift(() => Conversions.Required(Grasshopper1.Instance, subject: nameof(Migrated)))
           from members in Calls.Many(() => host.CreateAndMigrate(xml, PointF.Empty))
           from added in members.MapM(member => IO.lift(() => Fault.Unless(document.Objects.Add(member), RhinoReason.Declined, member.InstanceId)))
           select unit;

    private IO<Document> Read(Opening opening, Option<(string Path, Option<SessionEntry> Recovery)> stored)
        => this switch {
            Empty or Migrated => IO.lift(static () => Document.NewInactiveDocument()).OnMainThread,
            Fragment fragment => IO.lift(fragment.Decode).OnMainThread,
            OnDisk or Recovered => IO.lift(stored.ToFin(Fault.Of(RhinoReason.Missing, this))).Bind(file =>
                IO.lift(() => {
                    DocumentIO io = new(document: null, opening.TrackFiles && file.Recovery.IsNone, opening.ReportErrors, retainRoot: false, opening.ResolvePlugins);
                    return io.Open(file.Path)
                        ? Conversions.Required(io.Document, subject: file.Path)
                        : Fault.Of(RhinoReason.Unreadable, file.Path);
                })
                | @catch(static error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>(),
                    error => IO.fail<Document>(Fault.Of(RhinoReason.Missing, file.Path, inner: error)))
                | @catch(IoFailure, error => IO.fail<Document>(Fault.Of(RhinoReason.Unreadable, file.Path, inner: error)))).OnMainThread,
            Clipboard { Kind: ClipboardKind.Instance } => IO.fail<Document>(Fault.Of(RhinoReason.Unsupported, ClipboardKind.Instance)),
            Clipboard { Kind: var kind } => IO.lift(() => Conversions.Known(kind).Bind(known => {
                DocumentIO io = new(document: null, trackFiles: false, opening.ReportErrors, retainRoot: false, opening.ResolvePlugins);
                return io.Paste(known) ? Conversions.Required(io.Document, subject: known) : Fault.Of(RhinoReason.Missing, known);
            })).OnMainThread,
            Content { Stream: var stream } => (stream is MemoryStream memory ? Decoded(memory) : (
                from buffer in use(static () => new MemoryStream())
                from copied in IO.liftAsync(environment => stream.CopyToAsync(buffer, environment.Token).ToUnit())
                from rewound in IO.lift(() => buffer.Seek(0, SeekOrigin.Begin))
                from document in Decoded(buffer)
                select document).Bracket())
                | @catch(IoFailure, error => IO.fail<Document>(Fault.Of(RhinoReason.Unreadable, stream, inner: error))),
        };

    private static IO<Document> Decoded(Stream stream)
        => IO.lift(() => {
            using BinaryReader reader = new(stream, Encoding.UTF8, leaveOpen: true);
            return new Document(GrasshopperIO.IO.ReadNodeFromStream(reader, context: null));
        }).OnMainThread;
}

public closed record GrasshopperTarget {
    public sealed record File(FilePath Path) : GrasshopperTarget;

    public sealed record Copy(FilePath Path) : GrasshopperTarget {
        public BackupMethod Backup { get; init; } = BackupMethod.Default;
        public Option<string> Stamp { get; init; }
    }

    public sealed record Export(FilePath Path) : GrasshopperTarget;

    public sealed record Content(Stream Stream) : GrasshopperTarget;

    public sealed record Clipboard(ObjectQuery Objects, ClipboardKind Kind) : GrasshopperTarget;

    public sealed record Parent(DocumentBag Bag) : GrasshopperTarget;

    public sealed record Discard(DocumentBag Bag) : GrasshopperTarget;

    public Option<GrasshopperIO.DataBase.Compression> Compression { get; init; }
    public bool TrackFiles { get; init; }
    public bool ReportErrors { get; init; }

    public IO<Unit> Write(Document document, FileContents contents) {
        DocumentIO Writer() {
            DocumentIO io = new(document, TrackFiles, ReportErrors);
            _ = Compression.Iter(value => io.Compression = value);
            return io;
        }

        IO<Unit> Written(Func<DocumentIO, bool> write)
            => DocumentEdit.Exclusive(document, (IO.lift(() => Fault.Unless(write(Writer()), RhinoReason.Unwritable, this))
                | @catch(GrasshopperSource.IoFailure, error => IO.fail<Unit>(Fault.Of(RhinoReason.Unwritable, this, inner: error)))).OnMainThread);

        return this switch {
            File file => Written(io => io.Save(file.Path.To(), contents)),
            Copy copy => IO.lift(() => Conversions.Known(copy.Backup))
                >> Written(io => io.SaveCopy(copy.Path.To(), contents, copy.Backup, copy.Stamp.ValueUnsafe())),
            Export export => Written(io => io.Export(export.Path.To(), contents)),
            Content { Stream: var stream } => ((
                from buffer in stream is MemoryStream memory ? IO.pure(memory) : use(static () => new MemoryStream())
                from encoded in DocumentEdit.Exclusive(document, IO.lift(() => {
                    Node node = Node.Create(nameof(Document));
                    document.Store(node, contents);
                    using BinaryWriter writer = new(buffer, Encoding.UTF8, leaveOpen: true);
                    GrasshopperIO.IO.WriteNodeToStream(node, writer, context: null);
                }).OnMainThread)
                from written in ReferenceEquals(stream, buffer) ? unitIO
                    : IO.liftAsync(environment => stream.WriteAsync(buffer.GetBuffer().AsMemory(0, checked((int)buffer.Length)), environment.Token).AsTask().ToUnit())
                select unit).Bracket())
                | @catch(GrasshopperSource.IoFailure, error => IO.fail<Unit>(Fault.Of(RhinoReason.Unwritable, this, inner: error))),
            Clipboard { Objects: var objects, Kind: var kind } => (
                from supported in IO.lift(() => Conversions.Known(kind)
                    .Bind(known => Fault.Unless(known is ClipboardKind.Global or ClipboardKind.Local, RhinoReason.Unsupported, known)))
                from fragment in GrasshopperSource.Capture(document, objects)
                from detached in Scopes.Acquired(IO.lift(fragment.Decode), GrasshopperSource.Close)
                from selected in new ObjectQuery.Everything().Select(detached, SelectionMode.Include)
                from copied in IO.lift(() => Fault.Unless(new DocumentIO(detached, TrackFiles, ReportErrors).Copy(kind), RhinoReason.Declined, kind))
                select unit).Bracket().OnMainThread,
            Parent parent => Returned(parent.Bag),
            Discard discard => Returned(discard.Bag),
        };

        IO<Unit> Returned(DocumentBag bag)
            => DocumentEdit.Exclusive(document, (from head in IO.lift(() => Fault.Unless(bag.All.Any(stack => stack.Head == document), RhinoReason.Missing, document.Identity))
                                                 from hidden in Scopes.Changed(
                                                     () => document.Display.Enabled,
                                                     enabled => ignore((!enabled || document.State is not (DocumentState.Closing or DocumentState.Closed)) && (document.Display.Enabled = enabled)),
                                                     value: false)
                                                 from popped in IO.lift(() => Fault.Unless(bag.Pop(document, this is Parent), RhinoReason.Declined, document.Identity))
                                                 select unit).Bracket().OnMainThread);
    }
}
