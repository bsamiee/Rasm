using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Materials.Designs;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("""
    Formed maps as files of one folder, each named by a number for all that decides it. What this process or an earlier one formed is read, so a job that was stopped goes on with what is missing.
    A design, a picture or a library that changed takes another number, and its maps form again
    """)]
public sealed record MaterialCache(string Folder) {
    [Description("As its files are written. Uncompressed ones are read where they are looked at, others whole")]
    public MaterialExr Format { get; init; } = new() { Compression = ExrCompression.Uncompressed };

    [Description("Share of the free room of the disk its files take at most, the oldest going first. Omit to keep every one. Maps in use can be read until they are let go")]
    public Option<double> Share { get; init; }

    [Description("Tile of a design, all stored properties where none is named. One with walls, strokes or surroundings of its own is refused, as only its caller has a number for them")]
    public IO<MaterialMaps> Maps(
        MaterialLibrary library, MaterialDesign design, MaterialDomain.Tile tile, Seq<MaterialProperty> properties = default, float memory = 0f, WorkPace? pace = null, Option<IProgress<double>> progress = default)
        => from bare in IO.lift(Fault.Unless(tile.Instance is { Walls.IsEmpty: true, Strokes.IsEmpty: true } && tile.Surroundings == new MaterialSurroundings(), MaterialReason.Invalid, nameof(MaterialDomain.Surroundings)))
           from identity in design.Identity
           let asked = properties.IsEmpty ? material_texel.Properties : properties.Distinct().Strict()
           from maps in Maps(Key(identity, library, tile, asked), stream => (from program in use(library.Compile(design))
                                                                             from raster in use(program.Raster(tile, memory, pace))
                                                                             from written in raster.Archive(stream, asked, Format, progress: progress)
                                                                             select written).Bracket())
           select maps;

    private Fin<FilePath> FileOf(UInt128 key) => FilePath.From(Path.GetFullPath(Path.Join(Folder, $"{key.ToString("x32", CultureInfo.InvariantCulture)}{ImageFormat.Exr.Extension}")));

    private IO<MaterialMaps> Read(FilePath file)
        => Format.Read(file.To()).Bind(static found => IO.lift(found.Head.Map(static import => import.Maps).ToFin(Fault.Of(ImagingReason.NoSamples, nameof(MaterialMaps)))));

    public IO<Option<MaterialMaps>> Find(UInt128 key) => IO.lift(() => FileOf(key)).Bind(Find);

    private IO<Option<MaterialMaps>> Find(FilePath file)
        => File.Exists(file.To())
            ? Read(file).Map(static maps => Some(maps)) | @catch(static error => !error.IsCancellation && (error.IsExpected || error.HasException<FileNotFoundException>()),
                static _ => IO.pure(Option<MaterialMaps>.None))
            : IO.pure(Option<MaterialMaps>.None);

    [Description("Maps under a number of the caller's, else formed now into a stream, as MaterialRaster.Archive writes them")]
    public IO<MaterialMaps> Maps(UInt128 key, Func<Stream, IO<Unit>> form)
        => from file in IO.lift(() => FileOf(key))
           from held in Find(file)
           from maps in held.Match(Some: IO.pure, None: () => from written in FilePublication.Write(file, form, durability: Durability.Atomic)
                                                              from formed in Read(file)
                                                              from swept in IO.lift(Swept)
                                                              select formed)
           select maps;

    private static UInt128 Key(UInt128 design, MaterialLibrary library, MaterialDomain.Tile tile, Seq<MaterialProperty> properties)
        => ContentKeys.Of("Tile", hash => hash.Integer(design).Integer(library.Digest).Integer(tile.Extent.Width).Integer(tile.Extent.Height)
            .Rows(Seq(tile.Width, tile.Overlap, tile.Feather), static (rows, length) => rows.Optional(length, static (held, stated) => held.Number(stated.Meters.ToDouble())))
            .Optional(tile.Stretch, static (held, share) => held.Single(share)).Integer((int)tile.Edges.Across).Integer((int)tile.Edges.Down)
            .Vector(tile.OriginMeters).Matrix(Matrix4x4.CreateFromQuaternion(tile.Turn))
            .Integer(tile.Instance.Identity.Object).Integer(tile.Instance.Identity.Instance).Integer(tile.Instance.Identity.Face)
            .Rows(properties, static (rows, property) => rows.Integer((int)property)));

    private Unit Swept() => Share.Iter(share => {
        Seq<FileInfo> kept = toSeq(new DirectoryInfo(Folder).EnumerateFiles($"{new string('?', 32)}{ImageFormat.Exr.Extension}").OrderByDescending(static file => file.LastWriteTimeUtc)).Strict();
        double room = share * new DriveInfo(Path.GetFullPath(Folder)).AvailableFreeSpace;
        ignore(kept.Zip(kept.Scan(0L, static (sum, file) => sum + file.Length).Tail, static (file, through) => (File: file, Through: through)).Filter(row => row.Through > room).Iter(static row => row.File.Delete()));
    });
}
