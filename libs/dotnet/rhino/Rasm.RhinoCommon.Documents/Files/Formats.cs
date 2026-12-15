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

    internal static FileExtension Native { get; } = FileExtension.Create(".3dm");

    public static ModelFormat Default { get; } = Read();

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

    internal static bool Accepts(FilePath path) => path.Extension.Exists(static extension => string.Equals(extension.To(), Native.To(), StringComparison.OrdinalIgnoreCase));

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
            null => ([], new Writing.Document(new ArchivableDictionary(), Dialogs: false)),
            Prompted => ([], new Writing.Document(new ArchivableDictionary(), Dialogs: true)),
            ModelFormat model => ([], new Writing.Model(model)),
            PlugInFormat plugIn => ([], new Writing.Document(plugIn.Options, Dialogs: false)),
            FileObjWriteOptions options => (Named(".obj"), new Writing.Direct((doc, path) => Answered(FileObj.Write(path, doc, options), path))),
            FilePlyWriteOptions options => (Named(".ply"), new Writing.Direct((doc, path) => Answered(FilePly.Write(path, doc, options), path))),
            FileSlcWriteOptions options => (Named(".slc"), new Writing.Direct((doc, path) => Fault.Unless(FileSlc.Write(path, doc, options), RhinoReason.Declined, path))),
            File3dsWriteOptions options => (Named(".3ds"), Typed(options.ToDictionary())),
            File3mfWriteOptions options => (Named(".3mf"), Typed(options.ToDictionary())),
            FileAiWriteOptions options => (Named(".ai"), Typed(options.ToDictionary())),
            FileAmfWriteOptions options => (Named(".amf"), Typed(options.ToDictionary())),
            FileCdWriteOptions options => (Named(".cd"), Typed(options.ToDictionary())),
            FileCsvWriteOptions options => (Named(".csv"), Typed(options.ToDictionary())),
            FileDwgWriteOptions options => (Named(".dwg", ".dxf"), Typed(options.ToDictionary())),
            FileFbxWriteOptions options => (Named(".fbx"), Typed(options.ToDictionary())),
            FileGltfWriteOptions options => (Named(".gltf", ".glb"), Typed(options.ToDictionary())),
            FileGtsWriteOptions options => (Named(".gts"), Typed(options.ToDictionary())),
            FileIgsWriteOptions options => (Named(".igs", ".iges"), Typed(options.ToDictionary())),
            FileLwoWriteOptions options => (Named(".lwo"), Typed(options.ToDictionary())),
            FileNwdWriteOptions options => (Named(".nwd"), Typed(options.ToDictionary())),
            FilePovWriteOptions options => (Named(".pov"), Typed(options.ToDictionary())),
            FileRawWriteOptions options => (Named(".raw"), Typed(options.ToDictionary())),
            FileSatWriteOptions options => (Named(".sat"), Typed(options.ToDictionary())),
            FileSkpWriteOptions options => (Named(".skp"), Typed(options.ToDictionary())),
            FileStlWriteOptions options => (Named(".stl"), Typed(options.ToDictionary())),
            FileStpWriteOptions options => (Named(".stp", ".step"), Typed(options.ToDictionary())),
            FileTxtWriteOptions options => (Named(".txt"), Typed(options.ToDictionary())),
            FileUdoWriteOptions options => (Named(".udo"), Typed(options.ToDictionary())),
            FileUsdWriteOptions options => (Named(".usd", ".usda", ".usdc", ".usdz"), Typed(options.ToDictionary())),
            FileVdaWriteOptions options => (Named(".vda"), Typed(options.ToDictionary())),
            FileVrmlWriteOptions options => (Named(".wrl"), Typed(options.ToDictionary())),
            FileX3dvWriteOptions options => (Named(".x3dv"), Typed(options.ToDictionary())),
            FileX_TWriteOptions options => (Named(".x_t"), Typed(options.ToDictionary())),
            FileXamlWriteOptions options => (Named(".xaml"), Typed(options.ToDictionary())),
        };

    private static Seq<FileExtension> Named(params ReadOnlySpan<string> extensions) => toSeq(extensions.ToArray()).Map(FileExtension.Create).Strict();

    private static Writing Typed(ArchivableDictionary options) => new Writing.Document(options, Dialogs: false);

    private static Fin<Unit> Answered(WriteFileResult result, FilePath path)
        => result switch {
            WriteFileResult.Success => unit,
            WriteFileResult.Cancel => Errors.Cancelled,
            WriteFileResult.Failure => Fault.Of(RhinoReason.Declined, (path, result)),
        };
}

public readonly union ReadFormat(
    PlugInFormat, Prompted,
    File3dsReadOptions, FileAiReadOptions, FileDgnReadOptions, FileDstReadOptions, FileDwgReadOptions, FileEpsReadOptions, FileFbxReadOptions,
    FileGHSReadOptions, FileLwoReadOptions, FileObjReadOptions, FilePdfReadOptions, FilePlyReadOptions, FileRawReadOptions, FileSkpReadOptions,
    FileStlReadOptions, FileStpReadOptions, FileSvgReadOptions, FileSwReadOptions, FileTxtReadOptions, FileVrmlReadOptions) {
    public IO<RhinoDoc> OpenHeadless(FilePath path)
        => from present in IO.lift(() => Fault.Unless(File.Exists(path), RhinoReason.Missing, path))
           from rows in Exchange.FileTypes(PlugInType.FileImport)
           from accepted in IO.lift(() => Fault.Unless(
               this is not Prompted && (ModelFormat.Accepts(path) || rows.Exists(row => row.Accepts(path))), RhinoReason.Unsupported, (Path: path, Format: this)))
           from opened in Reading switch {
               Reading.Document document => IO.lift(() => Optional(RhinoDoc.OpenHeadless(path, document.Options)).ToFin(Fault.Of(RhinoReason.Unreadable, path))),
               Reading.Direct direct => IO.lift(static () => Conversions.Required(RhinoDoc.CreateHeadless(null)))
                   .Bind(doc => IO.lift(() => direct.Read(doc, path)).Map(_ => doc) | @catch(error => IO.lift(doc.Dispose) >> IO.fail<RhinoDoc>(error))),
           }
           select opened;

    internal Reading Reading
        => this switch {
            null => new Reading.Document(new ArchivableDictionary(), Dialogs: false),
            Prompted => new Reading.Document(new ArchivableDictionary(), Dialogs: true),
            PlugInFormat plugIn => new Reading.Document(plugIn.Options, Dialogs: false),
            FileObjReadOptions options => new Reading.Direct((doc, path) => Fault.Unless(FileObj.Read(path, doc, options), RhinoReason.Declined, path)),
            File3dsReadOptions options => Typed(options.ToDictionary()),
            FileAiReadOptions options => Typed(options.ToDictionary()),
            FileDgnReadOptions options => Typed(options.ToDictionary()),
            FileDstReadOptions options => Typed(options.ToDictionary()),
            FileDwgReadOptions options => Typed(options.ToDictionary()),
            FileEpsReadOptions options => Typed(options.ToDictionary()),
            FileFbxReadOptions options => Typed(options.ToDictionary()),
            FileGHSReadOptions options => Typed(options.ToDictionary()),
            FileLwoReadOptions options => Typed(options.ToDictionary()),
            FilePdfReadOptions options => Typed(options.ToDictionary()),
            FilePlyReadOptions options => Typed(options.ToDictionary()),
            FileRawReadOptions options => Typed(options.ToDictionary()),
            FileSkpReadOptions options => Typed(options.ToDictionary()),
            FileStlReadOptions options => Typed(options.ToDictionary()),
            FileStpReadOptions options => Typed(options.ToDictionary()),
            FileSvgReadOptions options => Typed(options.ToDictionary()),
            FileSwReadOptions options => Typed(options.ToDictionary()),
            FileTxtReadOptions options => Typed(options.ToDictionary()),
            FileVrmlReadOptions options => Typed(options.ToDictionary()),
        };

    private static Reading Typed(ArchivableDictionary options) => new Reading.Document(options, Dialogs: false);
}

internal closed record Writing {
    internal sealed record Document(ArchivableDictionary Options, bool Dialogs) : Writing;

    internal sealed record Model(ModelFormat Format) : Writing;

    internal sealed record Direct(Func<RhinoDoc, FilePath, Fin<Unit>> Write) : Writing;
}

internal closed record Reading {
    internal sealed record Document(ArchivableDictionary Options, bool Dialogs) : Reading;

    internal sealed record Direct(Func<RhinoDoc, FilePath, Fin<Unit>> Read) : Reading;
}
