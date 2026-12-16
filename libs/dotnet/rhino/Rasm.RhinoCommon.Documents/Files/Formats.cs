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

    internal (rasm_rhino_write_flags Stated, rasm_rhino_write_flags Values) Flags
        => Seq((Setting: Textures, Flag: rasm_rhino_write_flags.textures), (Setting: TemporaryFile, Flag: rasm_rhino_write_flags.temporary_file),
                (Setting: Autosave, Flag: rasm_rhino_write_flags.autosave))
            .Fold((Stated: rasm_rhino_write_flags.none, Values: rasm_rhino_write_flags.none), static (held, row) => row.Setting.Fold(held, (stated, on) => (
                Stated: stated.Stated | row.Flag,
                Values: on ? stated.Values | row.Flag : stated.Values)));

    internal IO<Unit> Lower(FileWriteOptions options)
        => IO.lift(() => ignore((
                options.UseCompression, options.WriteGeometryOnly, options.IncludeRenderMeshes, options.IncludePreviewImage, options.IncludeBitmapTable,
                options.WriteUserData, options.IncludeHistory, options.FileVersion, options.Xform, options.CreateBackupFiles, options.CreateOtherBackupFiles,
                options.BackupFileFolder) = (
                Compressed, GeometryOnly, RenderMeshes, PreviewImage, Bitmaps, PlugInData, History, Version.IfNone(options.FileVersion), Placement.IfNone(options.Xform),
                Backups.IsSome, Backups.Map(static backups => backups.OtherFormats).IfNone(options.CreateOtherBackupFiles),
                Backups.Bind(static backups => backups.Folder).Map(static folder => folder.To()).IfNone(options.BackupFileFolder))));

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

    internal Writing Writing => Lowered.Writing;

    private (Seq<FileExtension> Extensions, Writing Writing) Lowered
        => this switch {
            null => ([], new Writing.Document(new ArchivableDictionary())),
            Prompted => ([], new Writing.Prompted()),
            ModelFormat model => ([ModelFormat.Extension], new Writing.Model(model)),
            PlugInFormat plugIn => ([plugIn.Extension], new Writing.Document(plugIn.Options)),
            FileObjWriteOptions options => (Named(".obj"), new Writing.Direct((doc, path) => Answered(FileObj.Write(path, doc, options), path))),
            FilePlyWriteOptions options => (Named(".ply"), new Writing.Direct((doc, path) => Answered(FilePly.Write(path, doc, options), path))),
            FileSlcWriteOptions options => (Named(".slc"), new Writing.Direct((doc, path) => Fault.Unless(FileSlc.Write(path, doc, options), RhinoReason.Declined, path))),
            File3dsWriteOptions options => Typed(options.ToDictionary(), ".3ds"),
            File3mfWriteOptions options => Typed(options.ToDictionary(), ".3mf"),
            FileAiWriteOptions options => Typed(options.ToDictionary(), ".ai"),
            FileAmfWriteOptions options => Typed(options.ToDictionary(), ".amf"),
            FileCdWriteOptions options => Typed(options.ToDictionary(), ".cd"),
            FileCsvWriteOptions options => Typed(options.ToDictionary(), ".csv"),
            FileDwgWriteOptions options => Typed(options.ToDictionary(), ".dwg", ".dxf"),
            FileFbxWriteOptions options => Typed(options.ToDictionary(), ".fbx"),
            FileGltfWriteOptions options => Typed(options.ToDictionary(), ".gltf", ".glb"),
            FileGtsWriteOptions options => Typed(options.ToDictionary(), ".gts"),
            FileIgsWriteOptions options => Typed(options.ToDictionary(), ".igs", ".iges"),
            FileLwoWriteOptions options => Typed(options.ToDictionary(), ".lwo"),
            FileNwdWriteOptions options => Typed(options.ToDictionary(), ".nwd"),
            FilePovWriteOptions options => Typed(options.ToDictionary(), ".pov"),
            FileRawWriteOptions options => Typed(options.ToDictionary(), ".raw"),
            FileSatWriteOptions options => Typed(options.ToDictionary(), ".sat"),
            FileSkpWriteOptions options => Typed(options.ToDictionary(), ".skp"),
            FileStlWriteOptions options => Typed(options.ToDictionary(), ".stl"),
            FileStpWriteOptions options => Typed(options.ToDictionary(), ".stp", ".step"),
            FileTxtWriteOptions options => Typed(options.ToDictionary(), ".txt"),
            FileUdoWriteOptions options => Typed(options.ToDictionary(), ".udo"),
            FileUsdWriteOptions options => Typed(options.ToDictionary(), ".usd", ".usda", ".usdc", ".usdz"),
            FileVdaWriteOptions options => Typed(options.ToDictionary(), ".vda"),
            FileVrmlWriteOptions options => Typed(options.ToDictionary(), ".wrl"),
            FileX3dvWriteOptions options => Typed(options.ToDictionary(), ".x3dv"),
            FileX_TWriteOptions options => Typed(options.ToDictionary(), ".x_t"),
            FileXamlWriteOptions options => Typed(options.ToDictionary(), ".xaml"),
        };

    private static Seq<FileExtension> Named(params ReadOnlySpan<string> extensions) => toSeq(extensions.ToArray()).Map(FileExtension.Create).Strict();

    private static (Seq<FileExtension> Extensions, Writing Writing) Typed(ArchivableDictionary options, params ReadOnlySpan<string> extensions)
        => (Named(extensions), new Writing.Document(options));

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
        => from reading in IO.pure(Reading)
           from present in path.Existing
           from accepted in FileTypeRow.Accepts([ModelFormat.Extension], path)
               ? IO.pure(value: true)
               : Exchange.FileTypes(PlugInType.FileImport).Map(rows => rows.Exists(row => row.Accepts(path)))
           from opened in (reading, accepted) switch {
               (Reading.Document { Options: var options }, true) => IO.lift(() => Optional(RhinoDoc.OpenHeadless(path, options)).ToFin(Fault.Of(RhinoReason.Unreadable, path))),
               (Reading.Direct { Read: var read }, true) => IO.lift(static () => Conversions.Required(RhinoDoc.CreateHeadless(file3dmTemplatePath: null)))
                   .Bind(doc => IO.lift(() => read(doc, path)).Map(_ => doc) | @catch(error => IO.lift(doc.Dispose) >> IO.fail<RhinoDoc>(error))),
               (Reading.Prompted, _) or (_, false) => IO.fail<RhinoDoc>(Fault.Of(RhinoReason.Unsupported, (Path: path, Format: reading))),
           }
           select opened;

    internal Reading Reading
        => this switch {
            null => new Reading.Document(new ArchivableDictionary()),
            Prompted => new Reading.Prompted(),
            PlugInFormat plugIn => new Reading.Document(plugIn.Options),
            FileObjReadOptions options => new Reading.Direct((doc, path) => Fault.Unless(FileObj.Read(path, doc, options), RhinoReason.Declined, path)),
            File3dsReadOptions options => new Reading.Document(options.ToDictionary()),
            FileAiReadOptions options => new Reading.Document(options.ToDictionary()),
            FileDgnReadOptions options => new Reading.Document(options.ToDictionary()),
            FileDstReadOptions options => new Reading.Document(options.ToDictionary()),
            FileDwgReadOptions options => new Reading.Document(options.ToDictionary()),
            FileEpsReadOptions options => new Reading.Document(options.ToDictionary()),
            FileFbxReadOptions options => new Reading.Document(options.ToDictionary()),
            FileGHSReadOptions options => new Reading.Document(options.ToDictionary()),
            FileLwoReadOptions options => new Reading.Document(options.ToDictionary()),
            FilePdfReadOptions options => new Reading.Document(options.ToDictionary()),
            FilePlyReadOptions options => new Reading.Document(options.ToDictionary()),
            FileRawReadOptions options => new Reading.Document(options.ToDictionary()),
            FileSkpReadOptions options => new Reading.Document(options.ToDictionary()),
            FileStlReadOptions options => new Reading.Document(options.ToDictionary()),
            FileStpReadOptions options => new Reading.Document(options.ToDictionary()),
            FileSvgReadOptions options => new Reading.Document(options.ToDictionary()),
            FileSwReadOptions options => new Reading.Document(options.ToDictionary()),
            FileTxtReadOptions options => new Reading.Document(options.ToDictionary()),
            FileVrmlReadOptions options => new Reading.Document(options.ToDictionary()),
        };
}

internal closed record Writing {
    internal sealed record Document(ArchivableDictionary Options) : Writing;

    internal sealed record Prompted : Writing;

    internal sealed record Model(ModelFormat Format) : Writing;

    internal sealed record Direct(Func<RhinoDoc, FilePath, Fin<Unit>> Write) : Writing;
}

internal closed record Reading {
    internal sealed record Document(ArchivableDictionary Options) : Reading;

    internal sealed record Prompted : Reading;

    internal sealed record Direct(Func<RhinoDoc, FilePath, Fin<Unit>> Read) : Reading;
}
