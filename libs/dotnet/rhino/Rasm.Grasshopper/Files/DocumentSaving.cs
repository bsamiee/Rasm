using System.Runtime.CompilerServices;
using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI.Canvas;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Saving {
    public FileContents Contents { get; init; } = FileContents.All;
    public Option<GrasshopperIO.DataBase.Compression> Compression { get; init; }
    public BackupMethod Backup { get; init; } = BackupMethod.Default;
    public Option<string> Stamp { get; init; }
    public Option<Action<Archive>> Sidecars { get; init; }
    public bool TrackFiles { get; init; }
    public bool ReportErrors { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentSaving {

    // --- [FILES]

    extension(Document document) {
        public IO<Unit> Save(FilePath path, Saving? saving = null)
            => Published(document, path, saving ?? new Saving()).Bind(saved => IO.lift(() => {
                _ = document.File.HasPath || document.File.DeleteAutoSaveFile();
                document.File.Path = path.To();
            }).Bind(_ => when(document.Modifications == saved, IO.lift(document.Unmodify)).As()).OnMainThread);

        public IO<Unit> SaveCopy(FilePath path, Saving? saving = null) => Published(document, path, saving ?? new Saving()).Map(unit);
    }

    private static IO<int> Published(Document document, FilePath path, Saving saving)
        => (from allowed in IO.lift(() => Fault.Unless(!Settings.SandBox || !File.Exists(path.To())
                    || (!RhinoApp.IsRunningUnattended && SandBoxAllowsSave(owner: null, path.To())), RhinoReason.Declined, path)).OnMainThread
            from staged in Scopes.Acquired(IO.lift(() => {
                _ = Directory.CreateDirectory(path.Folder.To());
                return path.Folder[NamePart.Create($".{Guid.NewGuid():N}"), path.Extension.IfNone(static () => FileExtension.Create(DocumentIO.G2ZipExtension))];
            }), static file => IO.lift(() => File.Delete(file.To())))
            from saved in document.Exclusively(IO.lift(() => Written(document, staged, path, saving)).OnMainThread)
            from added in saving.Sidecars.Traverse(add => Archive.Load(staged).Bind(archive => IO.lift(() => Try.lift(() => {
                archive.Compression = saving.Compression.IfNone(archive.Compression);
                add(archive);
                archive.Write(staged.To());
                Trust(owner: null, staged.To());
            }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, path, inner: error))))).As()
            from kept in BackedUp(document, path, saving)
            from published in FilePublication.Publish(staged, path)
            from tracked in when(saving.TrackFiles, IO.lift(() => RecentFiles.AddFile(path.To(), RecentFiles.State.Modified))).As()
            select saved).Bracket();

    private static Fin<int> Written(Document document, FilePath staged, FilePath path, Saving saving) {
        DocumentIO io = new(document, trackFiles: false, saving.ReportErrors);
        io.Compression = saving.Compression.IfNone(io.Compression);
        return Try.lift(() => StringComparer.OrdinalIgnoreCase.Equals(Path.GetExtension(path.To()), DocumentIO.G2SmlExtension)
                ? io.Export(staged.To(), saving.Contents)
                : io.SaveCopy(staged.To(), saving.Contents, BackupMethod.None)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unwritable, path, inner: error))
            .Bind(written => Fault.Unless(written, RhinoReason.Unwritable, path))
            .Map(_ => document.Modifications);
    }

    private static IO<Unit> BackedUp(Document document, FilePath path, Saving saving)
        => (from method in IO.lift(() => Conversions.Known(saving.Backup is BackupMethod.Default ? document.File.BackupMethod : saving.Backup))
            from copied in unless(method is BackupMethod.None or BackupMethod.Default || Settings.SandBox || !File.Exists(path.To()),
                IO.lift(() => Try.lift(() => File.Copy(path.To(), ResolvePath(new DocumentIO(document), path.To(),
                    method is BackupMethod.UserFolder && !Directory.Exists(document.File.BackupUserFolder) ? BackupMethod.SameFolder : method,
                    saving.Stamp.IfNone(document.File.BackupTimestampWithFallback)))).Run()
                    .MapFail(error => Fault.Of(RhinoReason.Unwritable, (path, method), inner: error)))).As()
            select unit).OnMainThread;

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern bool SandBoxAllowsSave(DocumentIO? owner, string file);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern string ResolvePath(DocumentIO writer, string file, BackupMethod method, string stampFormat);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    private static extern void Trust([UnsafeAccessorType("Grasshopper2.Doc.TrustedFiles, Grasshopper2")] object? owner, string path);

    // --- [CONTENT]

    extension(Document document) {
        public IO<Unit> Write(Stream stream, FileContents contents = FileContents.All)
            => document.Exclusively(IO.lift(() => {
                Node node = Node.Create(nameof(Document));
                document.Store(node, contents);
                return GrasshopperIO.IO.WriteNodeToByteArray(node, document.File.Path);
            }).OnMainThread).Bind(bytes => IO.liftAsync(environment => stream.WriteAsync(bytes.AsMemory(), environment.Token).AsTask().ToUnit()));

        public IO<DefinitionFragment> Capture(ObjectQuery objects)
            => document.Exclusively(IO.lift(Fin<DefinitionFragment> () => {
                Seq<IDocumentObject> roots = objects.Find(document).Map(static member => member.FoundingObject).Distinct().Strict();
                Seq<IDocumentObject> descendants = Reachability.From(roots,
                    static members => members.Bind(static member => member is GroupObject group ? toSeq(group.Content) : []));
                HashSet<Guid> selected = toHashSet((roots + descendants).Map(static member => member.InstanceId));
                return Fault.Unless(!selected.IsEmpty, RhinoReason.Missing, objects).Map(_ => {
                    Node root = Node.Create(nameof(Document));
                    GrasshopperIO.IWriter writer = root;
                    document.Objects.Store(writer.CreateWriter(nameof(Document.Objects)), member => selected.Contains(member.InstanceId));
                    return new DefinitionFragment(GrasshopperIO.IO.WriteNodeToByteArray(root, document.File.Path)) {
                        Origin = Conversions.Present(document.File.Path).Bind(static path => FilePath.From(path).ToOption()),
                    };
                });
            }).OnMainThread);

        public IO<Unit> CopyToClipboard(ObjectQuery objects, ClipboardKind kind = ClipboardKind.Global)
            => (from supported in IO.lift(() => Conversions.Known(kind)
                    .Bind(static known => Fault.Unless(known is ClipboardKind.Global or ClipboardKind.Local, RhinoReason.Unsupported, known)))
                from fragment in document.Capture(objects)
                from detached in Scopes.Acquired(IO.lift(fragment.Decoded), DocumentOpening.Close)
                from selected in ObjectQuery.Everything.Select(detached, SelectionMode.Include)
                from copied in IO.lift(() => Fault.Unless(new DocumentIO(detached, trackFiles: false, reportErrors: false).Copy(kind), RhinoReason.Declined, kind))
                select unit).Bracket().OnMainThread;
    }
}
