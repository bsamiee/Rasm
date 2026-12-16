using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Collections;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Prompted;

public sealed record PlugInFormat(FileExtension Extension, ArchivableDictionary Options);

public sealed record Backups(Option<FolderPath> Folder = default, bool OtherFormats = false);

public sealed record ModelFormat {
    private ModelFormat() { }

    internal static FileExtension Extension { get; } = FileExtension.Create(".3dm");

    private static readonly Lazy<ModelFormat> s_default = new(Read);

    public static ModelFormat Default => s_default.Value;

    public Option<int> Version { get; init; }

    public bool Compressed { get; init; }

    public bool GeometryOnly { get; init; }

    public bool RenderMeshes { get; init; }

    public bool PreviewImage { get; init; }

    public bool Bitmaps { get; init; }

    public Option<bool> Textures { get; init; }

    public bool PlugInData { get; init; }

    public bool History { get; init; }

    public Option<bool> TemporaryFile { get; init; }

    public Option<bool> Autosave { get; init; }

    public Option<Transform> Placement { get; init; }

    public Option<Backups> Backups { get; init; }

    internal (rhino_write_flags Stated, rhino_write_flags Values) Flags
        => Seq((Setting: Textures, Flag: rhino_write_flags.textures), (Setting: TemporaryFile, Flag: rhino_write_flags.temporary_file),
                (Setting: Autosave, Flag: rhino_write_flags.autosave))
            .Fold((Stated: rhino_write_flags.none, Values: rhino_write_flags.none), static (held, row) => row.Setting.Fold(held, (stated, on) => (
                Stated: stated.Stated | row.Flag,
                Values: on ? stated.Values | row.Flag : stated.Values)));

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

    internal Fin<bool> SaveAs(RhinoDoc doc, FilePath path)
        => from textures in Textures.ToFin(Fault.Of(RhinoReason.Unavailable, this))
           from supported in Fault.Unless(TemporaryFile.IsNone && Autosave.IsNone && Placement.IsNone && Backups == Default.Backups && History == Default.History
                && (PreviewImage == Default.PreviewImage || PreviewImage == RenderMeshes) && (Bitmaps == Default.Bitmaps || Bitmaps == textures),
                RhinoReason.Unavailable, this)
           select doc.SaveAs(path, Version.IfNone(0), saveSmall: !RenderMeshes, saveTextures: textures,
                saveGeometryOnly: GeometryOnly, savePluginData: PlugInData, useCompression: Compressed);

    private static ModelFormat Read() {
        using FileWriteOptions options = new();
        return new ModelFormat {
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
        };
    }
}

public readonly union WriteFormat(
    ModelFormat, PlugInFormat, Prompted,
    File3dsWriteOptions, File3mfWriteOptions, FileAiWriteOptions, FileAmfWriteOptions, FileCdWriteOptions, FileCsvWriteOptions,
    FileDwgWriteOptions, FileFbxWriteOptions, FileGltfWriteOptions, FileGtsWriteOptions, FileIgsWriteOptions, FileLwoWriteOptions,
    FileNwdWriteOptions, FileObjWriteOptions, FilePlyWriteOptions, FilePovWriteOptions, FileRawWriteOptions, FileSatWriteOptions,
    FileSkpWriteOptions, FileSlcWriteOptions, FileStlWriteOptions, FileStpWriteOptions, FileTxtWriteOptions, FileUdoWriteOptions,
    FileUsdWriteOptions, FileVdaWriteOptions, FileVrmlWriteOptions, FileX3dvWriteOptions, FileX_TWriteOptions, FileXamlWriteOptions) {
    public Seq<FileExtension> Extensions => Lowered.Extensions;

    internal (Seq<FileExtension> Extensions, Writing Writing) Lowered
        => this switch {
            null => ([], default),
            Prompted prompt => ([], prompt),
            ModelFormat model => ([ModelFormat.Extension], model),
            PlugInFormat plugIn => ([plugIn.Extension], new Func<ArchivableDictionary>(() => plugIn.Options)),
            FileObjWriteOptions options => (Named(".obj"), new Func<RhinoDoc, FilePath, Fin<Unit>>((doc, path) => Answered(FileObj.Write(path, doc, options), path))),
            FilePlyWriteOptions options => (Named(".ply"), new Func<RhinoDoc, FilePath, Fin<Unit>>((doc, path) => Answered(FilePly.Write(path, doc, options), path))),
            FileSlcWriteOptions options => (Named(".slc"), new Func<RhinoDoc, FilePath, Fin<Unit>>((doc, path) => Fault.Unless(FileSlc.Write(path, doc, options), RhinoReason.Declined, path))),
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
            FileXamlWriteOptions options => Typed(options.ToDictionary, ".xaml"),
        };

    private static Seq<FileExtension> Named(params Seq<string> extensions) => extensions.Map(FileExtension.Create).Strict();

    private static (Seq<FileExtension> Extensions, Writing Writing) Typed(Func<ArchivableDictionary> options, params Seq<string> extensions)
        => (Named(extensions), options);

    private static Fin<Unit> Answered(WriteFileResult result, FilePath path)
        => Conversions.Known(result).Bind(known => known switch {
            WriteFileResult.Success => Fin.Succ(unit),
            WriteFileResult.Cancel => Errors.Cancelled,
            WriteFileResult.Failure => Fault.Of(RhinoReason.Declined, (path, known)),
        });
}

public readonly union ReadFormat(
    PlugInFormat, Prompted,
    File3dsReadOptions, FileAiReadOptions, FileDgnReadOptions, FileDstReadOptions, FileDwgReadOptions, FileEpsReadOptions, FileFbxReadOptions,
    FileGHSReadOptions, FileLwoReadOptions, FileObjReadOptions, FilePdfReadOptions, FilePlyReadOptions, FileRawReadOptions, FileSkpReadOptions,
    FileStlReadOptions, FileStpReadOptions, FileSvgReadOptions, FileSwReadOptions, FileTxtReadOptions, FileVrmlReadOptions) {
    public IO<RhinoDoc> OpenHeadless(FilePath path)
        => (from format in IO.pure(this)
            from present in path.Existing
            from accepted in FileTypeRow.Accepts([ModelFormat.Extension], path)
                ? IO.pure(value: true)
                : Exchange.FileTypes(PlugInType.FileImport).Map(rows => rows.Exists(row => row.Accepts(path)))
            from supported in IO.lift(Fault.Unless(accepted, RhinoReason.Unsupported, path))
            from reading in IO.lift(format.For(path))
            from opened in reading switch {
                ArchivableDictionary options => IO.lift(() => Optional(RhinoDoc.OpenHeadless(path, options)).ToFin(Fault.Of(RhinoReason.Unreadable, path))),
                Func<RhinoDoc, FilePath, Fin<Unit>> read => Products.Transfer(static () => RhinoDoc.CreateHeadless(file3dmTemplatePath: null),
                    doc => IO.lift(() => read(doc, path)).Map(_ => doc)),
                Prompted or null => IO.fail<RhinoDoc>(Fault.Of(RhinoReason.Unsupported, (path, format))),
            }
            select opened).OnMainThread;

    internal Fin<Reading> For(FilePath path)
        => this switch {
            null => Fin.Succ<Reading>(new ArchivableDictionary()),
            Prompted prompt => Fin.Succ<Reading>(prompt),
            PlugInFormat plugIn => Fault.Unless(FileTypeRow.Accepts([plugIn.Extension], path), RhinoReason.Mismatched, (path, plugIn.Extension))
                .Map<Reading>(_ => plugIn.Options),
            FileObjReadOptions options => Fault.Unless(FileTypeRow.Accepts([FileExtension.Create(".obj")], path), RhinoReason.Mismatched, path)
                .Map<Reading>(_ => new Func<RhinoDoc, FilePath, Fin<Unit>>((doc, file) => Fault.Unless(FileObj.Read(file, doc, options), RhinoReason.Declined, file))),
            File3dsReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileAiReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileDgnReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileDstReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileDwgReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileEpsReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileFbxReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileGHSReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileLwoReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FilePdfReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FilePlyReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileRawReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileSkpReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileStlReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileStpReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileSvgReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileSwReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileTxtReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
            FileVrmlReadOptions options => Fin.Succ<Reading>(options.ToDictionary()),
        };
}

internal readonly union Writing(ModelFormat, Prompted, Func<ArchivableDictionary>, Func<RhinoDoc, FilePath, Fin<Unit>>);

internal readonly union Reading(ArchivableDictionary, Prompted, Func<RhinoDoc, FilePath, Fin<Unit>>);
