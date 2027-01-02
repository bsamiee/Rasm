using System.Runtime.CompilerServices;
using Eto.Drawing;
using GH_IO.Serialization;
using Grasshopper;
using Grasshopper.Kernel;
using Grasshopper2;
using Grasshopper2.Components.Standard;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Migration;
using Grasshopper2.Extensions;
using Grasshopper2.Framework;
using Grasshopper2.Interop;
using Grasshopper2.Parameters;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using GrasshopperIO.DataBase;
using NodaTime;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.PlugIns;
using Rasm.RhinoCommon;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DefinitionFragment(ReadOnlyMemory<byte> Content) {
    public Option<FilePath> Origin { get; init; }
}

public sealed record Grasshopper1Content(string Xml);

public enum RecentPeriod { Today, Yesterday, ThisWeek, ThisMonth, Older }

public enum MissingPlugins { Placeholders, Ask, Install, InstallFleeting }

public sealed record Opening {
    public Option<DocumentBag> Bag { get; init; }
    public Option<Document> Parent { get; init; }
    public Seq<Document> Blocking { get; init; }
    public MissingPlugins Missing { get; init; }
    public MigrationLevel Migration { get; init; } = MigrationLevel.Total;
    public NodaTime.Duration TimestampTolerance { get; init; } = NodaTime.Duration.FromSeconds(1);
    public Option<IProgress<string>> Log { get; init; }
    public bool TrackFiles { get; init; }
    public bool ReportErrors { get; init; }
}

public sealed record Saving {
    public static Saving Snippet(string name, string? info = null, string? section = null, FilePath? icon = null, bool selectedOnly = false)
        => new() {
            Contents = selectedOnly ? (FileContents.Small & ~FileContents.Objects) | FileContents.SelectedObjects : FileContents.Small,
            Backup = BackupMethod.None,
            Sidecars = Some<Action<Archive>>(archive => DocumentIO.AddSnippetFilesToArchive(archive, name, info, section, icon?.To())),
        };

    public FileContents Contents { get; init; } = FileContents.All;
    public Option<GrasshopperIO.DataBase.Compression> Compression { get; init; }
    public BackupMethod Backup { get; init; } = BackupMethod.Default;
    public Option<string> Stamp { get; init; }
    public Option<Action<Archive>> Sidecars { get; init; }
    public bool TrackFiles { get; init; }
    public bool ReportErrors { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DefinitionFiles {
    private static bool Interactive => !RhinoApp.IsRunningUnattended && !RhinoApp.IsRunningHeadless;

    extension(Document) {
        public static IO<Document> Open(DefinitionSource source, Opening? opening = null)
            => InstalledPlugins.Reached(LoadState.Plugins).Bind(_ => Opened(source, opening ?? new Opening()));
    }

    extension(DocumentBag bag) {
        public IO<Document> Open(FilePath path, OpenDocumentOptions options = OpenDocumentOptions.Default)
            => IO.lift(() => {
                HashSet<DocumentStack> prior = toHashSet(bag.All);
                return from opened in Fault.Unless(bag.TryOpenDocument(path.To(), options), RhinoReason.Declined, path)
                       from stack in toSeq(bag.All).Find(stack => !prior.Contains(stack) || (!options.HasFlag(OpenDocumentOptions.Detach)
                           && StringComparer.OrdinalIgnoreCase.Equals(stack.Root.File.Path, path.To()))).ToFin(Fault.Of(RhinoReason.Declined, path))
                       select stack.Head;
            }).OnMainThread;

        public IO<Unit> Return(Document child, bool accept)
            => child.Exclusively((
                from stack in IO.lift(() => toSeq(bag.All).Find(stack => stack.Head == child).ToFin(Fault.Of(RhinoReason.Missing, child.Identity)))
                let owned = Owned(child.Parent?.ParentObject switch {
                    Cluster cluster when child.Parent != cluster && accept && child.Modified => child.Cons(toSeq(cluster.EntangledClusters).Map(static peer => peer.InnerDocument)),
                    Cluster cluster when child.Parent != cluster => Seq(child),
                    _ when child.Parent is null || stack.Root == child => Seq(child),
                    _ => [],
                })
                from hidden in Scopes.Changed(
                    () => child.Display.Enabled,
                    enabled => ignore((!enabled || child.State is not (DocumentState.Closing or DocumentState.Closed)) && (child.Display.Enabled = enabled)),
                    value: false)
                from popped in IO.lift(() => Fault.Unless(bag.Pop(child, accept), RhinoReason.Declined, child.Identity))
                    .Ensuring(IO.lift(() => Closed(owned, bag)).Flatten().OnMainThread)
                select unit).Bracket().OnMainThread);
    }

    internal static IO<Unit> Close(Document document)
        => IO.lift(() => Owned(Seq(document))).Bind(static owned => Closed(owned)).OnMainThread;

    private static Seq<Document> Owned(Seq<Document> roots)
        => roots.Bind(static root => root.Cons(toSeq(root.NestedDocuments()))).Distinct().Strict();

    private static Seq<Document> Mounted(Option<DocumentBag> bag)
        => bag.ToSeq().Bind(static held => toSeq(held.All.SelectMany(static stack => stack.Documents)));

    private static IO<Unit> Closed(Seq<Document> owned, DocumentBag? bag = null) {
        DocumentBag? editor = Editor.Instance?.Documents;
        HashSet<Document> mounted = toHashSet(Mounted(Optional(editor)) + Mounted(Optional(bag).Filter(held => held != editor)));
        HashSet<Document> candidates = toHashSet(owned);
        Seq<Document> shared = owned.IsEmpty || (owned.Count is 1 && bag is null) ? [] : toSeq(Document.AllDocuments.Where(document => !candidates.Contains(document))
            .SelectMany(static outside => outside.ChildDocuments()).Where(candidates.Contains)).Distinct().Strict();
        HashSet<Document> retained = toHashSet(Owned(shared + owned.Filter(document => document.State is DocumentState.Active || mounted.Contains(document)
            || (document.Parent is Cluster or Chain && document.Parent.ParentObject?.Document is { } parent && !candidates.Contains(parent)))));
        return owned.Filter(document => !retained.Contains(document) && document.State is not (DocumentState.Active or DocumentState.Closing or DocumentState.Closed))
            .Map(static document => IO.lift(() => document.Display.Enabled = false).Ensuring(IO.lift(document.Close)).Map(unit)).RunEvery();
    }

    // --- [SOURCES]

    private static bool IsGrasshopper1(string path) {
        string extension = Path.GetExtension(path);
        return StringComparer.OrdinalIgnoreCase.Equals(extension, DocumentIO.G1BinaryExtension) || StringComparer.OrdinalIgnoreCase.Equals(extension, DocumentIO.G1XmlExtension);
    }

    private static IO<Document> Opened(DefinitionSource source, Opening opening, Func<Document, Fin<Unit>>? place = null) {
        IO<Unit> Restore(Func<bool, IO<Seq<Fin<RestoreReport>>>> install)
            => opening.Missing switch {
                MissingPlugins.Placeholders or MissingPlugins.Ask => unitIO,
                MissingPlugins.Install or MissingPlugins.InstallFleeting => install(opening.Missing is MissingPlugins.InstallFleeting)
                    .Bind(static packages => IO.lift(packages.Traverse(identity).As())).Map(unit),
            };

        IO<Unit> Install(Func<Fin<PluginRequirements>> list)
            => Restore(temporary => IO.lift(() => list().IfFail(static _ => PluginRequirements.Empty))
                .Bind(plugins => plugins.Restore(temporary, opening.Log)));

        Seq<Document> Existing() => opening.Blocking + Mounted(opening.Bag);

        IO<Document> Fresh(IO<Document> read, Option<SessionEntry> recovery = default) {
            IO<Unit> Place(Document document, DocumentBag bag) => IO.lift(() => bag.Current).Bind(prior =>
                Scopes.Restoring(IO.lift(() => place?.Invoke(document)
                        ?? Fault.Unless(bag.Push(document, opening.Parent.ValueUnsafe()) && bag.Current == document, RhinoReason.Declined, document.Identity)),
                    IO.lift(() => ignore(prior.State is not (DocumentState.Closing or DocumentState.Closed)
                        && !bag[0].Documents.Contains(prior) && bag.Push(prior)))
                        .Ensuring(when(IO.lift(() => bag.All.Any(stack => stack.Head == document)), bag.Return(document, accept: false)).As()))).OnMainThread;

            IO<Document> Prepare(Document document)
                => from named in recovery.Traverse(entry => IO.lift(() => Private(fun(() => {
                    document.Identity = Conversions.Present(entry.Identity).IfNone(document.Identity);
                    document.File.Path = entry.OriginalPath;
                    document.File.FileOverwriteWarning = null;
                    document.Modify();
                }))).OnMainThread).As()
                   from found in Restore(temporary => document.RestorePlugins(temporary, opening.Log, Grasshopper2.Undo.ActionList.Empty)
                       .Map(static restored => restored.Packages))
                   from detached in when(source is Snippet, IO.lift(() => {
                       _ = document.Methods.DeselectAll();
                       document.File.FallbackName = document.File.FileName;
                       document.File.Path = null;
                   }).OnMainThread).As()
                   from placed in opening.Bag.Traverse(bag => Place(document, bag)).As()
                   select document;

            IO<Document> Acquire(IO<Document> create) {
                IO<Document> open = create.Transferring(Prepare, Close);
                return opening.Bag.IsSome ? open : Scopes.Acquired(open, Close);
            }

            IO<Document> Adopt(Document document) => document.State switch {
                DocumentState.Closing or DocumentState.Closed => IO.fail<Document>(Fault.Of(RhinoReason.Unavailable, document.Identity)),
                _ when source is Document || document.State is DocumentState.Active || document.Parent is not null
                    || Existing().Exists(held => held == document) || Mounted(Optional(Editor.Instance?.Documents)).Exists(held => held == document) => IO.pure(document),
                _ => Acquire(IO.pure(document)),
            };

            return IO.lift(() => Fault.Unless(opening.Parent.ForAll(ancestor =>
                opening.Bag.Exists(bag => bag.All.Any(stack => stack.Head == ancestor))), RhinoReason.Missing, opening.Parent)).OnMainThread
                >> (source.Borrowed ? read.Bind(Adopt).OnMainThread.Uninterrupted : Acquire(read));
        }

        IO<Document> Read(string path, bool track, Func<DocumentIO, Fin<Unit>> open)
            => IO.lift(() => new DocumentIO(document: null, track, opening.ReportErrors && Interactive, retainRoot: false, opening.Missing is MissingPlugins.Ask && Interactive))
                .Transferring(io => IO.lift(() => open(io).Bind(_ => Conversions.Required(io.Document, subject: path))),
                    static io => Optional(io.Document).Traverse(Close).As().Map(unit))
                .MapFail(error => Unreadable(path, error)).OnMainThread;

        IO<Document> Stored(string path, Option<SessionEntry> recovery = default) {
            bool track = opening.TrackFiles && recovery.IsNone && source is not Snippet;
            bool migrate = IsGrasshopper1(path);
            Option<string> original = recovery.Bind(static entry => Conversions.Present(entry.OriginalPath));
            IO<Document> Load() => Fresh(migrate
                ? Migrated(path, opening, original).Transferring(document => IO.lift(() => {
                    document.File.FallbackName = Path.GetFileNameWithoutExtension(original.IfNone(path));
                    document.Modify();
                    return document;
                }).Bind(loaded => when(track, IO.lift(() => RecentFiles.AddFile(path, RecentFiles.State.Unchanged))).As().Map(_ => loaded)).OnMainThread, Close)
                : Install(() => FilePath.From(path).Bind(DefinitionSummary.Required))
                    >> Read(path, track, io => Fault.Unless(io.Open(path), RhinoReason.Unreadable, path)),
                recovery.Filter(entry => !migrate || entry.Kind is SessionEntryKind.Unnamed));
            return source is Snippet ? Load() : IO.lift(() => Existing().Find(document => document.State is not (DocumentState.Closing or DocumentState.Closed)
                    && (StringComparer.OrdinalIgnoreCase.Equals(document.File.Path, path)
                        || original.Exists(name => StringComparer.OrdinalIgnoreCase.Equals(document.File.Path, name))
                        || recovery.Exists(entry => entry.Kind is SessionEntryKind.Unnamed && document.Identity == entry.Identity)))).OnMainThread
                .Bind(held => held.Match(Some: static document => IO.pure(document), None: Load));
        }

        return source switch {
            FilePath path => Stored(path.To()),
            Snippet snippet => Stored(snippet.File),
            Archive archive => Fresh(Install(() => DefinitionSummary.Required(archive)) >> Read(archive.Location, track: false, io =>
                Private(() => io.ResolveRequirements(archive, archive.Location)).Bind(proceed => Fault.Unless(proceed, RhinoReason.Declined, archive.Location))
                    .Bind(_ => Private(fun(() => io.ArchiveToDocument(archive)))))),
            SessionEntry entry => Conversions.Present(entry.AutoSavePath).Filter(path => entry switch {
                { Kind: SessionEntryKind.Unnamed } => true,
                _ when !File.Exists(path) => false,
                _ when !File.Exists(entry.OriginalPath) => true,
                _ => entry.WasModified && (entry.OriginalLastWriteUtc == default
                    || (File.GetLastWriteTimeUtc(entry.OriginalPath) - entry.OriginalLastWriteUtc).ToDuration() <= opening.TimestampTolerance),
            }).Match(Some: path => Stored(path, Some(entry)), None: () => Conversions.Present(entry.OriginalPath)
                .Match(Some: path => Stored(path), None: () => IO.fail<Document>(Fault.Of(RhinoReason.Missing, typeof(SessionEntry))))),
            Stream or DefinitionFragment or ClipboardKind => Fresh(Root(source).Bind(root => Install(() => Try.lift(() => DefinitionSummary.Required(root)).Run())
                >> IO.lift(() => new Document(root)).MapFail(static error => Unreadable(typeof(DefinitionFragment), error)).OnMainThread)),
            Grasshopper1Content content => Fresh(Migrated(content, opening)),
            Document live => Fresh(IO.pure(live)),
            IO<Document> made => Fresh(made),
            null => IO.fail<Document>(Fault.Of(RhinoReason.Missing, typeof(DefinitionSource))),
        };
    }

    internal static IO<Node> Objects(DefinitionSource source)
        => Root(source).Bind(node => IO.lift(() => Optional(node.FindNode(nameof(Document.Objects))).ToFin(Fault.Of(RhinoReason.Unreadable, node.Name))));

    private static IO<Node> Root(DefinitionSource source) {
        static IO<Node> Decode(Func<GrasshopperIO.IReader> read)
            => ArchiveFiles.Read(() => Try.lift(() => (Node)read()).Run().MapFail(static error => Unreadable(typeof(DefinitionFragment), error)));

        static Fin<Node> Graph(Archive archive) => archive.Decode(static content => content.GetRoot(ArchiveFiles.DocumentEntry));
        static Fin<Node> FileGraph(FilePath path) => ArchiveFiles.Loaded(path, static name => StringComparer.OrdinalIgnoreCase.Equals(name, ArchiveFiles.DocumentEntry)).Bind(Graph);
        static IO<Node> Live(Document document) => document.Exclusively(IO.lift(() => Stored(document)).OnMainThread);

        return source switch {
            Document live => Live(live),
            FilePath path when !IsGrasshopper1(path.To()) => ArchiveFiles.Read(() => FileGraph(path)),
            Snippet snippet => ArchiveFiles.Read(() => FilePath.From(snippet.File).Bind(FileGraph)),
            Archive archive => ArchiveFiles.Read(() => Graph(archive)),
            DefinitionFragment fragment => Decode(() => GrasshopperIO.IO.ReadNodeFromByteArray(fragment.Content.ToArray(), fragment.Origin.Map(static path => path.To()).ValueUnsafe())),
            Stream stream => IO.lift(static () => new MemoryStream()).Using(buffer =>
                IO.liftAsync(env => stream.CopyToAsync(buffer, env.Token).ToUnit()) >> Decode(() => {
                    buffer.Position = 0;
                    return GrasshopperIO.IO.ReadNodeFromStream(buffer, context: null);
                })),
            ClipboardKind kind => Clipboard(kind) >> IO.lift(() => Private(() => Optional(new DocumentIO().GetClipboard(kind)))
                .Bind(data => data.Filter(static bytes => bytes.Length > 0).ToFin(Fault.Of(RhinoReason.Missing, kind)))).OnMainThread
                .Bind(bytes => Decode(() => GrasshopperIO.IO.ReadNodeFromByteArray(bytes, pathHint: null))),
            _ => Document.Open(source).Bind(Live).Bracket(),
        };
    }

    private static IO<Unit> Clipboard(ClipboardKind kind)
        => IO.lift(Fault.Unless(kind is ClipboardKind.Global or ClipboardKind.Local, RhinoReason.Unsupported, kind));

    private static Error Unreadable(object subject, Error error) => error switch {
        _ when !RhinoResults.NotCancelled(error) || !error.IsExceptional => error,
        _ when error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>() => Fault.Of(RhinoReason.Missing, subject, inner: error),
        _ => Fault.Of(RhinoReason.Unreadable, subject, inner: error),
    };

    private static IO<Document> Migrated(Either<string, Grasshopper1Content> content, Opening opening, Option<string> originalPath = default)
        => (from level in IO.lift(Conversions.Known(opening.Migration))
            from host in IO.lift(static () => Grasshopper1.Instance)
                .MapFail(static error => Fault.Contextualize(error, RhinoReason.Unsupported, nameof(Grasshopper1)))
            from document in Migration.Read(host, content, opening, originalPath)
            select document).OnMainThread;

    private static class Migration {
        internal static IO<Document> Read(Grasshopper1 host, Either<string, Grasshopper1Content> content, Opening opening, Option<string> originalPath) {
            object subject = content.Match<object>(Left: static path => path, Right: static _ => typeof(Grasshopper1Content));
            Error unreadable = Fault.Of(RhinoReason.Unreadable, subject);

            IO<Document> Single(Grasshopper1Content item)
                => from source in IO.lift(() => Optional(host.CreateObject(item.Xml)).ToFin(unreadable))
                   from members in IO.lift(() => Private(() => source.Migrate(opening.Migration))
                       .Bind(objects => Optional(objects).Filter(static values => values.Length > 0).ToFin(unreadable)))
                   from moved in IO.lift(() => Private(fun(() => Grasshopper1.MoveObjects(members, PointF.Empty))))
                   from document in IO.lift(Document.NewInactiveDocument).Transferring(target =>
                       members.IterM(member => IO.lift(() => Fault.Unless(target.Objects.Add(member), RhinoReason.Declined, member.InstanceId))).Map(_ => target), Close)
                   select document;

            IO<Document> Convert(GH_Archive archive, GH_IReader reader)
                => IO.lift(static () => new GH_Document()).Using(original => IO.lift(() => {
                    bool read = original.Read(reader);
                    _ = opening.Log.Iter(log => archive.Messages?.ForEach(message => log.Report(message.Message)));
                    _ = content.IfLeft(_ => {
                        original.DestroyProxySources();
                        original.FilePath = archive.Path;
                    });
                    return Fault.Unless(read, RhinoReason.Unreadable, subject)
                        .Bind(_ => Private(() => DocumentIO.Convert1(new IGH_Document(original), opening.Migration)))
                        .Bind(document => Optional(document).ToFin(unreadable));
                }), static (original, converted) => Scopes.Restoring(IO.lift(original.Dispose), converted.ToOption().Traverse(Close).As().Map(unit)));

            return (unless(opening.Missing is MissingPlugins.Ask && Interactive, Scopes.Changed(static () => CentralSettings.m_tryGetUnknownObjects,
                        static enabled => CentralSettings.m_tryGetUnknownObjects = enabled, value: false)).As()
                    >> IO.lift(() => {
                        GH_Archive archive = new();
                        bool read = content.Match(Left: archive.ReadFromFile, Right: item => archive.Deserialize_Xml(item.Xml));
                        _ = originalPath.Iter(path => archive.Path = path);
                        return read && (archive.GetRootNode.FindChunk("Clipboard") ?? archive.GetRootNode.FindChunk("Definition")) is { } reader
                            ? Convert(archive, reader)
                            : content.Match(Left: _ => IO.fail<Document>(unreadable), Right: Single);
                    }).Flatten().MapFail(error => Unreadable(subject, error))).Bracket();
        }
    }

    // --- [SAVING]

    extension(Document document) {
        public IO<Unit> Save(FilePath path, Saving? saving = null)
            => Published(document, path, saving ?? new Saving()).Bind(saved => IO.lift(() => {
                _ = document.File.HasPath || document.File.DeleteAutoSaveFile();
                document.File.Path = path.To();
            }).Bind(_ => when(document.Modifications == saved, IO.lift(document.Unmodify)).As()).OnMainThread);

        public IO<Unit> SaveCopy(FilePath path, Saving? saving = null) => Published(document, path, saving ?? new Saving()).Map(unit);

        public IO<Unit> Write(Stream stream, FileContents contents = FileContents.All)
            => document.Exclusively(IO.lift(() => Stored(document, contents).Map(root => GrasshopperIO.IO.WriteNodeToByteArray(root, document.File.Path))).OnMainThread)
                .Bind(bytes => IO.liftAsync(environment => stream.WriteAsync(bytes.AsMemory(), environment.Token).AsTask().ToUnit()));

        public IO<DefinitionFragment> Capture(ObjectQuery objects)
            => Captured(document, objects, static (root, path) => new DefinitionFragment(GrasshopperIO.IO.WriteNodeToByteArray(root, path)) {
                Origin = Conversions.Present(path).Bind(static location => FilePath.From(location).ToOption()),
            });

        public IO<Unit> CopyToClipboard(ObjectQuery objects, ClipboardKind kind = ClipboardKind.Global)
            => from supported in Clipboard(kind)
               from bytes in Captured(document, objects, static (root, _) => GrasshopperIO.IO.WriteNodeToByteArray(root, pathHint: null))
               from copied in IO.lift(() => Private(() => new DocumentIO().SetClipboard(kind, bytes))
                   .Bind(success => Fault.Unless(success, RhinoReason.Declined, kind))).OnMainThread
               select unit;
    }

    private static IO<T> Captured<T>(Document document, ObjectQuery objects, Func<Node, string?, T> store)
        => document.Exclusively(IO.lift(Fin<T> () => {
            Seq<IDocumentObject> roots = objects.Find(document).Map(static member => member.FoundingObject).Distinct().Strict();
            Seq<IDocumentObject> descendants = GraphSearch.Reach(roots, static members => members.Bind(static member => member switch {
                GroupObject group => toSeq(group.Content),
                IPinCushion cushion => toSeq(cushion.Pins.AboveAndBelow.OfType<IDocumentObject>()),
                IPin pin => Optional(Pins.FindObject(pin)).Filter(target => Pins.BothAgree(pin, target)).ToSeq(),
                _ => [],
            }));
            HashSet<Guid> selected = toHashSet((roots + descendants).Map(static member => member.InstanceId));
            return Fault.Unless(!selected.IsEmpty, RhinoReason.Missing, objects).Bind(_ => {
                Node root = Node.Create(nameof(Document));
                GrasshopperIO.IWriter writer = root;
                document.Objects.Store(writer.CreateWriter(nameof(Document.Objects)), member => selected.Contains(member.InstanceId));
                return Serialized(root, selected.Count, objects).Map(_ => store(root, document.File.Path));
            });
        }).OnMainThread);

    private static Fin<Node> Stored(Document document, FileContents contents = FileContents.Minimal) {
        Node root = Node.Create(nameof(Document));
        int count = Count(document, contents);
        document.Store(root, contents);
        return Serialized(root, count, document.Identity).Map(_ => root);
    }

    internal static IO<Document> Snapshot(Document document, FileContents contents = FileContents.Small | FileContents.Projection, Document? editing = null) {
        IO<Node> read = IO.lift(() => Stored(document, contents));
        return (from root in editing == document ? read : document.Exclusively(read)
                from copy in Scopes.Acquired(IO.lift(() => new Document(root)), Close)
                from ready in IO.lift(() => Fault.Unless(copy.Objects.Count == root.FindNode(nameof(Document.Objects))?.NodeCount, RhinoReason.Unreadable, document.Identity))
                from hidden in IO.lift(() => copy.Display.Enabled = false)
                select copy).OnMainThread;
    }

    private static int Count(Document document, FileContents contents)
        => contents.HasFlag(FileContents.SelectedObjects) ? document.Objects.SelectedCount : contents.HasFlag(FileContents.Objects) ? document.Objects.Count : 0;

    private static Fin<Unit> Serialized(Node root, int count, object subject)
        => Fault.Unless(root.FindNode(nameof(Document.Objects))?.NodeCount == count, RhinoReason.Unwritable, subject);

    private static IO<int> Published(Document document, FilePath path, Saving saving) {
        bool export = StringComparer.OrdinalIgnoreCase.Equals(Path.GetExtension(path.To()), DocumentIO.G2SmlExtension);

        Fin<(int Revision, Option<Archive> Archive)> Written(FilePath staged) {
            DocumentIO io = new(document, trackFiles: false, saving.ReportErrors && Interactive, retainRoot: true);
            io.Compression = saving.Compression.IfNone(io.Compression);
            int count = Count(document, saving.Contents);
            int revision = document.Modifications;
            Fin<Option<Archive>> written = saving.Sidecars.IsSome && !io.ReportErrors && !Settings.SandBox
                ? Private(() => io.DocumentToArchive(staged.To(), io.Compression, saving.Contents)).Map(Some)
                : Try.lift(() => export ? io.Export(staged.To(), saving.Contents) : io.SaveCopy(staged.To(), saving.Contents, BackupMethod.None)).Run()
                    .Bind(success => Fault.Unless(success, RhinoReason.Unwritable, path)).Map(static _ => Option<Archive>.None);
            return written.MapFail(error => error.IsExceptional ? Fault.Contextualize(error, RhinoReason.Unwritable, path) : error)
                .Bind(archive => Serialized(io.DocumentRoot, count, path).Map(_ => (revision, archive)));
        }

        IO<Unit> Added(FilePath staged, Option<Archive> content, Action<Archive> add)
            => content.Match(Some: static archive => IO.pure(archive), None: () => Archive.Load(staged)).Bind(archive => IO.lift(() => Try.lift(() => {
                archive.Compression = saving.Compression.IfNone(archive.Compression);
                add(archive);
                archive.Write(staged.To());
            }).Run().MapFail(error => Fault.Contextualize(error, RhinoReason.Unwritable, path))))
                >> IO.lift(() => Private(fun(() => TrustedFiles.Trust(staged.To())))
                    .IfFail(static error => Session.Failed(error)));

        return (from supported in IO.lift(Fault.Unless(!export || saving.Sidecars.IsNone, RhinoReason.Unsupported, path))
                from allowed in IO.lift(Fin<bool> () => (Settings.SandBox && File.Exists(path.To()), Interactive) switch {
                    (false, _) => true,
                    (true, false) => false,
                    (true, true) => Private(() => DocumentIO.SandBoxAllowsSave(path.To())),
                }).OnMainThread
                from permitted in IO.lift(Fault.Unless(allowed, RhinoReason.Declined, path))
                from staged in Scopes.Acquired(IO.lift(() => {
                    _ = Directory.CreateDirectory(path.Folder.To());
                    return path.Folder[NamePart.Create($".{Guid.NewGuid():N}"), path.Extension.IfNone(static () => FileExtension.Create(DocumentIO.G2ZipExtension))];
                }), static file => IO.lift(() => File.Delete(file.To())))
                from saved in document.Exclusively(IO.lift(() => Written(staged)).OnMainThread)
                from added in saving.Sidecars.Traverse(add => Added(staged, saved.Archive, add)).As()
                from kept in BackedUp(document, path, saving)
                from published in FilePublication.Publish(staged, path)
                from tracked in when(saving.TrackFiles, IO.lift(() => RecentFiles.AddFile(path.To(), RecentFiles.State.Modified))).As()
                select saved.Revision).Bracket();
    }

    private static IO<Unit> BackedUp(Document document, FilePath path, Saving saving)
        => (from method in IO.lift(() => Conversions.Known(saving.Backup is BackupMethod.Default ? document.File.BackupMethod : saving.Backup))
            from copied in unless(method is BackupMethod.None or BackupMethod.Default || Settings.SandBox || !File.Exists(path.To()),
                IO.lift(() => Private(() => new DocumentIO(document).ResolvePath(path.To(),
                    method is BackupMethod.UserFolder && !Directory.Exists(document.File.BackupUserFolder) ? BackupMethod.SameFolder : method,
                    saving.Stamp.IfNone(document.File.BackupTimestampWithFallback)))
                    .Bind(backup => Try.lift(() => File.Copy(path.To(), backup)).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, (path, method), inner: error))))).As()
            select unit).OnMainThread;

    private static Fin<T> Private<T>(Func<T> call, [CallerArgumentExpression(nameof(call))] string member = "")
        => Try.lift(call).Run().MapFail(error => error.HasException<MissingMemberException>() || error.HasException<TypeLoadException>()
            ? Fault.Of(RhinoReason.Unsupported, $"{new HostCall(member)} of Grasshopper {typeof(DocumentIO).Assembly.GetName().Version}", inner: error) : error);

    // --- [RECENT_FILES]

    public static IO<Seq<(RecentPeriod Period, Seq<RecentFiles.File> Files)>> Recent(TimeProvider time,
        Func<LocalDate, LocalDate>? weekStart = null, Func<LocalDate, LocalDate>? monthStart = null)
        => IO.lift(() => {
            LocalDate today = LocalDate.FromDateTime(time.GetLocalNow().Date);
            LocalDate yesterday = today.PlusDays(-1);
            LocalDate week = weekStart?.Invoke(today) ?? today.PlusWeeks(-1);
            LocalDate month = monthStart?.Invoke(today) ?? today.PlusDays(-31);
            return toSeq(RecentFiles.GetFiles().Where(static entry => File.Exists(entry.Path))
                .GroupBy(entry => LocalDate.FromDateTime(TimeZoneInfo.ConvertTimeFromUtc(entry.Time, time.LocalTimeZone)) switch {
                    var date when date >= today => RecentPeriod.Today,
                    var date when date == yesterday => RecentPeriod.Yesterday,
                    var date when date >= week => RecentPeriod.ThisWeek,
                    var date when date >= month => RecentPeriod.ThisMonth,
                    _ => RecentPeriod.Older,
                }).OrderBy(static group => group.Key))
                .Map(static group => (Period: group.Key, Files: toSeq(group).Strict())).Strict();
        });

    public static IO<Unit> Remember(FilePath path, RecentFiles.State state = RecentFiles.State.Unchanged)
        => IO.lift(() => Fault.Unless(path.To().AsSpan().IndexOfAny(',', '\r', '\n') < 0, RhinoReason.Invalid, path).Map(_ => fun(() => RecentFiles.AddFile(path.To(), state))()));

    public static IO<int> Forget(FilePath path)
        => IO.lift(() => RecentFiles.GetFiles().Count(entry => StringComparer.OrdinalIgnoreCase.Equals(entry.Path, path.To()) && RecentFiles.PurgeFile(entry.Path)));

    // --- [SESSIONS]

    public static IO<Seq<SessionEntry>> Recoverable
        => IO.lift(static () => Optional(SessionFile.TryLoad()).ToSeq().Bind(static record => toSeq(record.Entries))
            .Filter(static entry => entry is { WasModified: true, ParentEntryIndex: < 0 } && File.Exists(entry.AutoSavePath)).Strict());

    extension(Editor editor) {
        public IO<Unit> SaveSession
            => IO.lift(() => Fault.Unless(Settings.SandBox || (fun(editor.Documents.FlushModifiedAutoSavesForShutdown)().Return(anything: true)
                && SessionFile.TrySave(SessionFile.CaptureCurrent(editor.Documents))), RhinoReason.Unwritable, SessionFile.Path)).OnMainThread;

        public IO<Seq<(SessionEntry Entry, Fin<Document> Document)>> RestoreSession(Opening? opening = null)
            => IO.lift(() => Settings.ReinstateSession.Value ? Optional(SessionFile.TryLoad()) : Option<SessionRecord>.None)
                .Bind(record => record.Filter(static session => session.Entries.Length > 0)
                    .Match(Some: session => InstalledPlugins.Reached(LoadState.Plugins) >> Restored(editor.Documents, session, opening ?? new Opening()),
                        None: static () => IO.pure(Seq<(SessionEntry Entry, Fin<Document> Document)>()))).OnMainThread;
    }

    private static IO<Seq<(SessionEntry Entry, Fin<Document> Document)>> Restored(DocumentBag bag, SessionRecord record, Opening opening) {
        Opening options = opening with { Bag = Some(bag) };
        Seq<(SessionEntry Entry, int Index)> entries = toSeq(record.Entries).Map(static (entry, index) => (Entry: entry, Index: index))
            .Filter(static row => row.Entry is { } entry && (File.Exists(entry.OriginalPath) || File.Exists(entry.AutoSavePath))).Strict();

        IO<Document> Restore(SessionEntry entry, HashMap<int, Fin<Document>> previous)
            => entry.ParentEntryIndex < 0
                ? Opened(entry, options, document => Fault.Unless(bag.Queue(document, options.Parent.ValueUnsafe()), RhinoReason.Declined, document.Identity))
                : IO.lift(() => previous.Find(entry.ParentEntryIndex).Bind(static result => result.ToOption())
                    .ToFin(Fault.Of(RhinoReason.Missing, entry.ParentEntryIndex))).Bind(parent =>
                    Opened(entry, options with { Parent = Some(parent) }, child =>
                        from cluster in Conversions.Required(parent.Objects.Find(entry.ParentClusterId) as Cluster, subject: entry.ParentClusterId)
                        from active in Fault.Unless(bag.Push(parent) && bag.Current == parent, RhinoReason.Declined, parent.Identity)
                        from resumed in Private(() => cluster.BeginInnerDocumentEdit(child))
                        from placed in Fault.Unless(resumed == child && bag.Current == child, RhinoReason.Declined, child.Identity)
                        select unit));

        return IO.lift(bag.SuspendEvents).OnMainThread.Using(_ =>
            from restored in entries.OrderBy(static row => row.Entry.ParentEntryIndex >= 0).FoldM(HashMap<int, Fin<Document>>(), (previous, row) =>
                IO.lift(() => Restore(row.Entry, previous)).Flatten().Try().runFin.As()
                .Map(result => previous.Add(row.Index, result)))
            from active in IO.lift(() => restored.Find(record.ActiveEntryIndex).Bind(static result => result.ToOption())
                .Bind(document => toSeq(bag.All).Find(stack => stack.Documents.Contains(document))).Iter(stack => ignore(bag.Push(stack.Head)))).OnMainThread
            select entries.Map(row => (row.Entry, Document: restored[row.Index])).Strict(),
            static scope => IO.lift(scope.Dispose).OnMainThread);
    }
}
