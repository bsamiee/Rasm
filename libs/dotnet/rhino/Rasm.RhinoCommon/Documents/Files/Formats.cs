using Rasm.RhinoCommon.Bindings;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Collections;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlugInFormat(FileExtension Extension, ArchivableDictionary Options);
public sealed record Backups(Option<FolderPath> Folder = default, bool OtherFormats = false);

public sealed record ModelFormat {
    internal static FileExtension Extension { get; } = FileExtension.Create(".3dm");

    public static ModelFormat Default { get; } = new() {
        RenderMeshes = true,
        PreviewImage = true,
        Bitmaps = true,
        PlugInData = true,
        History = true,
    };

    public Option<int> Version { get; init; }
    public bool Compressed { get; init; }
    public bool GeometryOnly { get; init; }
    public bool RenderMeshes { get; init; }
    public bool PreviewImage { get; init; }
    public bool Bitmaps { get; init; }
    public HostSetting Textures { get; init; }
    public bool PlugInData { get; init; }
    public bool History { get; init; }
    public HostSetting TemporaryFile { get; init; }
    public HostSetting Autosave { get; init; }
    public HostSetting IncludeNotes { get; init; }
    public HostSetting IncludeReferenceModels { get; init; }
    public HostSetting SelectedSubobjects { get; init; }
    public Option<Transform> Placement { get; init; }
    public Option<Backups> Backups { get; init; }

    private ModelFormat() { }

    public static IO<ModelFormat> HostDefault
        => use(static () => new FileWriteOptions()).Map(static options => new ModelFormat {
            Compressed = options.UseCompression,
            GeometryOnly = options.WriteGeometryOnly,
            RenderMeshes = options.IncludeRenderMeshes,
            PreviewImage = options.IncludePreviewImage,
            Bitmaps = options.IncludeBitmapTable,
            PlugInData = options.WriteUserData,
            History = options.IncludeHistory,
            Backups = Conversions.Present(options.CreateBackupFiles, new Backups(
                Conversions.Present(options.BackupFileFolder).Bind(static folder => FolderPath.From(folder).ToOption()),
                options.CreateOtherBackupFiles)),
        }).Bracket().OnMainThread;

    internal Fin<(rhino_write_flags Stated, rhino_write_flags Values)> Flags
        => Seq(
                (Setting: Textures, Flag: rhino_write_flags.textures),
                (Setting: TemporaryFile, Flag: rhino_write_flags.temporary_file),
                (Setting: Autosave, Flag: rhino_write_flags.autosave),
                (Setting: IncludeNotes, Flag: rhino_write_flags.notes),
                (Setting: IncludeReferenceModels, Flag: rhino_write_flags.reference_models),
                (Setting: SelectedSubobjects, Flag: rhino_write_flags.selected_subobjects))
            .FoldM((Stated: rhino_write_flags.none, Values: rhino_write_flags.none), static (held, row) => row.Setting.Apply(held, enabled => (
                Stated: held.Stated | row.Flag,
                Values: enabled ? held.Values | row.Flag : held.Values))).As()
            .Bind(flags => Fault.Unless(flags.Stated is rhino_write_flags.none || Native.Available, RhinoReason.Unavailable, this).Map(_ => flags));

    internal static bool Accepts(FilePath path) => FileTypeRow.Accepts([Extension], path);

    internal Fin<Unit> Apply(FileWriteOptions options) {
        (options.UseCompression, options.WriteGeometryOnly, options.IncludeRenderMeshes, options.IncludePreviewImage,
            options.IncludeBitmapTable, options.WriteUserData, options.IncludeHistory, options.CreateBackupFiles) =
            (Compressed, GeometryOnly, RenderMeshes, PreviewImage, Bitmaps, PlugInData, History, Backups.IsSome);
        _ = Version.Iter(version => options.FileVersion = version);
        _ = Placement.Iter(placement => options.Xform = placement);
        _ = Backups.Iter(backups => options.CreateOtherBackupFiles = backups.OtherFormats);
        return Backups.Bind(static backups => backups.Folder).Traverse(folder =>
            Fault.Unless(Directory.Exists(folder), RhinoReason.Missing, folder).Map(_ => ignore(options.BackupFileFolder = folder))).As().Map(static _ => unit);
    }
}

public readonly union WriteFormat(
    ModelFormat, PlugInFormat, FilePdf,
    File3dsWriteOptions, File3mfWriteOptions, FileAiWriteOptions, FileAmfWriteOptions, FileCdWriteOptions, FileCsvWriteOptions,
    FileDwgWriteOptions, FileFbxWriteOptions, FileGltfWriteOptions, FileGtsWriteOptions, FileIgsWriteOptions, FileLwoWriteOptions,
    FileNwdWriteOptions, FileObjWriteOptions, FilePlyWriteOptions, FilePovWriteOptions, FileRawWriteOptions, FileSatWriteOptions,
    FileSkpWriteOptions, FileSlcWriteOptions, FileStlWriteOptions, FileStpWriteOptions, FileTxtWriteOptions, FileUdoWriteOptions,
    FileUsdWriteOptions, FileVdaWriteOptions, FileVrmlWriteOptions, FileX3dvWriteOptions, FileX_TWriteOptions, FileXamlWriteOptions) {
    public Seq<FileExtension> Extensions => Lowered.Extensions;

    internal Fin<(rhino_write_flags Stated, rhino_write_flags Values)> Flags => this is ModelFormat model ? model.Flags : (rhino_write_flags.none, rhino_write_flags.none);

    internal (Seq<FileExtension> Extensions, Func<RhinoDoc, FilePath, DocumentFile, IO<DocumentSave>> Write) Lowered
        => this switch {
            null => ([], Stated(static _ => unit)),
            ModelFormat model => ([ModelFormat.Extension], Stated(model.Apply)),
            PlugInFormat plugIn => ([plugIn.Extension], Stated(options => Filled(options, plugIn.Options))),
            FilePdf pdf => (FileTypeRow.Named(".pdf"), (doc, path, file) => IO.lift(() => pdf.Write(path)).Map(_ => DocumentSave.Succeeded(doc, path, file))),
            FileObjWriteOptions options => (FileTypeRow.Named(".obj"), (doc, path, file) => Scopes.Changed(
                () => (options.ActualFilePathOnMac, options.WriteOptions.SuppressAllInput),
                held => (options.ActualFilePathOnMac, options.WriteOptions.SuppressAllInput) = held,
                (path.To(), !file.Dialogs)).Bind(_ => Direct(options.WriteOptions, doc, path, file, () => FileObj.Write(path, doc, options))).Bracket()),
            FilePlyWriteOptions options => (FileTypeRow.Named(".ply"), (doc, path, file) => Direct(options.WriteOptions, doc, path, file, () => FilePly.Write(path, doc, options))),
            FileSlcWriteOptions options => Direct(".slc", (path, doc) => FileSlc.Write(path, doc, options)),
            File3dsWriteOptions options => Typed(options.ToDictionary, ".3ds"),
            File3mfWriteOptions options => Typed(options.ToDictionary, ".3mf"),
            FileAiWriteOptions options => Typed(options.ToDictionary, ".ai"),
            FileAmfWriteOptions options => Typed(options.ToDictionary, ".amf"),
            FileCdWriteOptions options => Typed(options.ToDictionary, ".cd"),
            FileCsvWriteOptions options => Typed(options.ToDictionary, ".csv"),
            FileDwgWriteOptions options => Typed(options.ToDictionary, ".dwg", ".dxf"),
            FileFbxWriteOptions options => Typed(options.ToDictionary, ".fbx"),
            FileGltfWriteOptions options => Typed(options.ToDictionary, ".gltf", ".glb"),
            FileGtsWriteOptions options => Typed(options.ToDictionary, ".gts"),
            FileIgsWriteOptions options => Typed(options.ToDictionary, ".igs", ".iges"),
            FileLwoWriteOptions options => Typed(options.ToDictionary, ".lwo"),
            FileNwdWriteOptions options => Typed(options.ToDictionary, ".nwd"),
            FilePovWriteOptions options => Typed(options.ToDictionary, ".pov"),
            FileRawWriteOptions options => Typed(options.ToDictionary, ".raw"),
            FileSatWriteOptions options => Typed(options.ToDictionary, ".sat"),
            FileSkpWriteOptions options => Typed(options.ToDictionary, ".skp"),
            FileStlWriteOptions options => Typed(options.ToDictionary, ".stl"),
            FileStpWriteOptions options => Typed(options.ToDictionary, ".stp", ".step"),
            FileTxtWriteOptions options => Typed(options.ToDictionary, ".txt"),
            FileUdoWriteOptions options => Typed(options.ToDictionary, ".udo"),
            FileUsdWriteOptions options => Typed(options.ToDictionary, ".usd", ".usda", ".usdc", ".usdz"),
            FileVdaWriteOptions options => Typed(options.ToDictionary, ".vda"),
            FileVrmlWriteOptions options => Typed(options.ToDictionary, ".wrl"),
            FileX3dvWriteOptions options => Typed(options.ToDictionary, ".x3dv"),
            FileX_TWriteOptions options => Typed(options.ToDictionary, ".x_t"),
            FileXamlWriteOptions options => Direct(".xaml", (path, doc) => FileXaml.Write(path, doc, options)),
        };

    private static (Seq<FileExtension> Extensions, Func<RhinoDoc, FilePath, DocumentFile, IO<DocumentSave>> Write) Typed(
        Func<ArchivableDictionary> options, params Seq<string> extensions) => (FileTypeRow.Named(extensions), Stated(host => Filled(host, options())));

    private static Func<RhinoDoc, FilePath, DocumentFile, IO<DocumentSave>> Stated(Func<FileWriteOptions, Fin<Unit>> state)
        => (doc, path, file) => DocumentSave.Written(doc, path, file, state);

    private static Fin<Unit> Filled(FileWriteOptions host, ArchivableDictionary options)
        => Fault.Unless(host.OptionsDictionary.ReplaceContentsWith(options), RhinoReason.Declined, options.Name);

    private static (Seq<FileExtension> Extensions, Func<RhinoDoc, FilePath, DocumentFile, IO<DocumentSave>> Write) Direct(string extension, Func<FilePath, RhinoDoc, bool> write)
        => (FileTypeRow.Named(extension), (doc, path, file) => IO.lift(() => Fault.Unless(write(path, doc), RhinoReason.Declined, path).Map(_ => DocumentSave.Succeeded(doc, path, file))));

    private static IO<DocumentSave> Direct(FileWriteOptions options, RhinoDoc doc, FilePath path, DocumentFile file, Func<WriteFileResult> write)
        => (Scopes.Changed(
                () => (options.SuppressDialogBoxes, options.WriteSelectedObjectsOnly, options.AllowUserInterfaceWithHeadlessDocument),
                held => (options.SuppressDialogBoxes, options.WriteSelectedObjectsOnly, options.AllowUserInterfaceWithHeadlessDocument) = held,
                (!file.Dialogs, file.Objects.IsNone && options.WriteSelectedObjectsOnly, file.AllowUserInterfaceWithHeadlessDocument.IfNone(file.Dialogs)))
            >> IO.lift(() => Answered(write(), path).Map(_ => DocumentSave.Succeeded(doc, path, file)))).Bracket();

    private static Fin<Unit> Answered(WriteFileResult result, FilePath path)
        => Conversions.Known(result).Bind(known => known switch {
            WriteFileResult.Success => Fin.Succ(unit),
            WriteFileResult.Cancel => Errors.Cancelled,
            WriteFileResult.Failure => Fault.Of(RhinoReason.Declined, (path, known)),
        });
}

internal readonly union Reading(Func<ArchivableDictionary>, Func<RhinoDoc, FilePath, Fin<Unit>>);

public readonly union ReadFormat(
    PlugInFormat,
    File3dsReadOptions, FileAiReadOptions, FileDgnReadOptions, FileDstReadOptions, FileDwgReadOptions, FileEpsReadOptions, FileFbxReadOptions,
    FileGHSReadOptions, FileLwoReadOptions, FileObjReadOptions, FilePdfReadOptions, FilePlyReadOptions, FileRawReadOptions, FileSkpReadOptions,
    FileStlReadOptions, FileStpReadOptions, FileSvgReadOptions, FileSwReadOptions, FileTxtReadOptions, FileVrmlReadOptions) {
    public Seq<FileExtension> Extensions => Lowered.Extensions;

    internal (Seq<FileExtension> Extensions, Reading Reading) Lowered
        => this switch {
            null => ([], new Func<ArchivableDictionary>(static () => new ArchivableDictionary())),
            PlugInFormat plugIn => ([plugIn.Extension], new Func<ArchivableDictionary>(() => plugIn.Options)),
            FileObjReadOptions options => (FileTypeRow.Named(".obj"),
                new Func<RhinoDoc, FilePath, Fin<Unit>>((doc, file) => Fault.Unless(FileObj.Read(file, doc, options), RhinoReason.Declined, file))),
            File3dsReadOptions options => Typed(options.ToDictionary, ".3ds"),
            FileAiReadOptions options => Typed(options.ToDictionary, ".ai"),
            FileDgnReadOptions options => Typed(options.ToDictionary, ".dgn"),
            FileDstReadOptions options => Typed(options.ToDictionary, ".dst"),
            FileDwgReadOptions options => Typed(options.ToDictionary, ".dwg", ".dxf"),
            FileEpsReadOptions options => Typed(options.ToDictionary, ".eps"),
            FileFbxReadOptions options => Typed(options.ToDictionary, ".fbx"),
            FileGHSReadOptions options => Typed(options.ToDictionary, ".gf", ".gft"),
            FileLwoReadOptions options => Typed(options.ToDictionary, ".lwo"),
            FilePdfReadOptions options => Typed(options.ToDictionary, ".pdf"),
            FilePlyReadOptions options => Typed(options.ToDictionary, ".ply"),
            FileRawReadOptions options => Typed(options.ToDictionary, ".raw"),
            FileSkpReadOptions options => Typed(options.ToDictionary, ".skp"),
            FileStlReadOptions options => Typed(options.ToDictionary, ".stl"),
            FileStpReadOptions options => Typed(options.ToDictionary, ".stp", ".step"),
            FileSvgReadOptions options => Typed(options.ToDictionary, ".svg"),
            FileSwReadOptions options => Typed(options.ToDictionary, ".sldprt", ".sldasm"),
            FileTxtReadOptions options => Typed(options.ToDictionary, ".txt", ".csv", ".xyz", ".pts", ".asc", ".cgo_asci"),
            FileVrmlReadOptions options => Typed(options.ToDictionary, ".wrl", ".vrml", ".iv"),
        };

    internal IO<RhinoDoc> OpenHeadless(FilePath path, bool allowDamage)
        => from format in IO.pure(this)
           from readable in path.Readable(allowDamage)
           from accepted in ModelFormat.Accepts(path)
               ? IO.pure(value: true)
               : DocumentFiles.FileTypes(PlugInType.FileImport).Map(rows => rows.Exists(row => row.Accepts(path)))
           from supported in IO.lift(Fault.Unless(accepted, RhinoReason.Unsupported, path))
           from reading in IO.lift(format.For(path))
           from opened in (reading switch {
               Func<ArchivableDictionary> options => DocumentSource.ReadHeadless(
                   IO.lift(() => Optional(RhinoDoc.OpenHeadless(path, options())).ToFin(Fault.Of(RhinoReason.Unreadable, path)))),
               Func<RhinoDoc, FilePath, Fin<Unit>> read => Scopes.Transfer(static () => RhinoDoc.CreateHeadless(file3dmTemplatePath: null),
                   doc => IO.lift(() => read(doc, path)).Map(_ => doc)),
               null => IO.fail<RhinoDoc>(Fault.Of(RhinoReason.Unsupported, (path, format))),
           }).OnMainThread
           select opened;

    internal Fin<Reading> For(FilePath path) {
        (Seq<FileExtension> Extensions, Reading Reading) lowered = Lowered;
        return Fault.Unless(lowered.Extensions.IsEmpty || FileTypeRow.Accepts(lowered.Extensions, path), RhinoReason.Mismatched, (path, this)).Map(_ => lowered.Reading);
    }

    private static (Seq<FileExtension> Extensions, Reading Reading) Typed(Func<ArchivableDictionary> options, params Seq<string> extensions) => (FileTypeRow.Named(extensions), options);
}
