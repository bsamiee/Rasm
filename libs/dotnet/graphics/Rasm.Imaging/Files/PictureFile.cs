using System.ComponentModel;
using System.Drawing;
using System.IO.Compression;
using System.IO.Hashing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Microsoft.Win32.SafeHandles;
using PDFtoImage;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using TinyEXR;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A picture file on disk, or the bytes of one under the name they go by")]
public sealed record ImageLocation(string Name, Option<ReadOnlyMemory<byte>> Data = default) {
    [Description("Which picture of a file that stacks several, from 0")]
    public int Page { get; init; }

    public ImageLocation(string name, ReadOnlyMemory<byte> data) : this(name, Some(data)) { }

    [Description("Names what this holds now, read this way")]
    internal UInt128 Digest(ImageReading reading)
        => new XxHash128().Text(Name).Integer(Page).Flag(reading.Values).Flag(reading.Partial)
            .Optional(reading.Layer, static (digest, layer) => digest.Text(layer))
            .Optional(Data, static (digest, data) => digest.Bytes(data.Span))
            .Optional(Data.IsSome ? None : FileStamp.At(Name), static (digest, stamp) => stamp.AppendDigest(digest))
            .GetCurrentHashAsUInt128();

    public static implicit operator ImageLocation(string path) => new(path);
}

[Description("How the pixels of a file are taken")]
public sealed record ImageReading {
    [Description("Layer, ink or plane to take in place of the whole picture")]
    public Option<string> Layer { get; init; }

    [Description("Takes samples as the numbers they are, with no color profile and no gain map applied")]
    public bool Values { get; init; }

    [Description("Takes what a damaged or unfinished file holds, each frame naming its damage, in place of failing")]
    public bool Partial { get; init; }
}

public sealed record EmbeddedGainMap(PixelFrame Samples, Color.Views.GainMap Settings, bool UsesBaseColorSpace, Option<Gamut> AlternateGamut) {
    [Description("Apply the map to the stored base or a window of it, in linear light of the working gamut the file names")]
    public Fin<Picture> Decode(PixelFrame basis, float displayHeadroom)
        => from encoding in basis.Content.Encoding.ToFin(Fault.Of(ImagingReason.Unsupported, basis.Content))
           from gamut in (UsesBaseColorSpace ? Some(encoding.Gamut) : AlternateGamut).ToFin(Fault.Of(ImagingReason.Missing, nameof(AlternateGamut)))
           from shown in Settings.Decode(Picture.Of(basis.Rebased(), ColorEncoding.Linear(gamut)), Picture.Of(Samples), displayHeadroom, basis.Size, Some((basis.Extent, basis.Origin)))
           select shown;
}

[Description("An open picture file. Its header is read, and its pixels are as regions of a stream are asked for")]
public sealed record OpenedImage(FileMetadata Metadata, IO<Seq<string>> Layers, Func<ImageReading, IO<PixelReader>> Pixels) {
    public IO<int> Pages { get; init; } = IO.pure(1);

    [Description("Stored base picture before the gain map is applied, usually the standard rendition")]
    public Option<IO<PixelReader>> Standard { get; init; }

    [Description("Normalized samples and settings of the embedded gain map, read on demand")]
    public IO<Option<EmbeddedGainMap>> GainMap { get; init; } = IO.pure(Option<EmbeddedGainMap>.None);

    [Description("The layers the picture was made from, where a TIFF or a PSD keeps them")]
    public IO<Option<PictureFile.Document>> Document { get; init; } = IO.pure(Option<PictureFile.Document>.None);

    [Description("An image whose file holds one picture, with the layers it was made from where there are any")]
    internal static OpenedImage Of(FileMetadata metadata, Func<ImageReading, IO<PixelReader>> pixels, Option<IO<Option<(OutputDepth Depth, Seq<DocumentLayer> Layers)>>> layers = default) {
        IO<Option<(OutputDepth Depth, Seq<DocumentLayer> Layers)>> held = layers.IfNone(IO.pure(Option<(OutputDepth Depth, Seq<DocumentLayer> Layers)>.None));
        return new(metadata, held.Map(static found => found.ToSeq().Bind(static row => row.Layers).Bind(static layer => layer.Names()).Strict()), reading => reading.Layer.Match(
            Some: name => held.Bind(found => IO.lift(found.ToSeq().Bind(static row => row.Layers).Bind(static layer => layer.Rasters()).Find(row => string.Equals(row.Layer.Name, name, StringComparison.Ordinal))
                .ToFin(Fault.Of(ImagingReason.NoSamples, name)))).Map(row => reading.Values ? row.Layer.Pixels.As(new PixelContent.Values()) : row.Layer.Pixels),
            None: () => pixels(reading))) {
            Document = held.Bind(found => found.Traverse(row => pixels(new()).Map(merged => new PictureFile.Document(row.Depth, row.Layers, merged))).As()),
        };
    }

    [Description("This picture as another kind of file, by the extension of its name. Losses of that file says what it cannot keep")]
    public IO<PictureFile> Converted(string path, OutputDepth depth, ImageReading? reading = null)
        => from pixels in Pixels(reading ?? new())
           from file in IO.lift(PictureFile.Of(pixels, path, depth))
           from standard in file is PictureFile.GainMap ? Standard.Traverse(static held => held).As() : IO.pure(Option<PixelReader>.None)
           select file is PictureFile.GainMap map ? map with { Standard = standard } : file;

    public IO<Unit> Save(string path, OutputDepth depth) => Converted(path, depth).Bind(file => file.Save(path, Metadata));
}

internal enum ImageFamily { Exr, Tiff, Pdf, Radiance, Raster }

internal readonly union ImageBytes(FileStream, ReadOnlyMemory<byte>);

public sealed record InkPlate(string Ink, PixelReader Coverage);

public closed record PictureFile {
    public sealed record Exr(Seq<ExrLayer<PixelReader>> Layers, OutputDepth Depth, ExrCompression Compression, bool Multipart) : PictureFile {
        public new Seq<ExrLayer<PixelReader>> Layers { get; init; } = Layers;

        public Map<string, string> Fields { get; init; }
        public Seq<HeaderAttribute> Attributes { get; init; }
        public Point DisplayOrigin { get; init; }
        public Option<ExrTiles> Tiles { get; init; }

        [Description("Opens a file whose planes, tiles or levels a caller chooses itself. Partial takes what a damaged or unfinished one holds")]
        public static IO<T> Open<T>(ImageLocation file, Func<ExrSource, IO<T>> read, bool partial = false)
            => Opened(file, input => input.Family is ImageFamily.Exr
                ? ExrSource.Opened(input.Bytes, file.Name, partial).Bind(read) : IO.fail<T>(Fault.Of(ImagingReason.UnknownFormat, file.Name)));

        public IO<Unit> Write(FileMetadata metadata, Stream stream, Func<Func<int, PixelReader, IO<Unit>>, IO<Unit>> produce) => ExrOutput.Write(this, metadata, stream, produce);
    }

    [Description("One picture in a file of any format. Losses names what the format cannot keep of it")]
    public sealed record Raster(PixelReader Pixels, ImageFormat Format, OutputDepth Depth) : PictureFile {
        private readonly Option<bool> _alpha;

        public new ImageFormat Format { get; init; } = Format;

        [Description("Keeps transparency. Without it the picture lies over black")]
        public bool Alpha { get => _alpha.IfNone(() => Pixels.Facts.HasFlag(ImageFacts.Alpha)); init => _alpha = value; }

        [Description("Quality of a lossy format, one of ImageFormat.Qualities")]
        public int Quality { get; init; } = ImageFormat.Quality;

        [Description("How a JPEG stores color")]
        public JpegColor Color { get; init; } = JpegColor.Ycbcr420;

        [Description("Stores a run of equal pixels once in a Targa")]
        public bool RunLength { get; init; } = true;
    }

    [Description("A picture for standard displays in a lossy format, with a map that expands it to the light it was made from")]
    public sealed record GainMap(PixelReader Pixels, ImageFormat Container) : PictureFile {
        [Description("What a standard display shows. Omit to tone map the light")]
        public Option<PixelReader> Standard { get; init; }

        public int Quality { get; init; } = ImageFormat.Quality;
    }

    public sealed record Separations(Seq<InkPlate> Plates, OutputDepth Depth) : PictureFile {
        public Option<ReadOnlyMemory<byte>> Profile { get; init; }
    }

    public sealed record Document : PictureFile {
        public OutputDepth Depth { get; }
        public new Seq<DocumentLayer> Layers { get; }
        [Description("What the visible layers show together")]
        public PixelReader Merged { get; }

        public static Seq<OutputDepth> Depths { get; } = ImageFormat.Tiff.Depths.Filter(Documents.Keys.ContainsKey).Strict();

        internal Document(OutputDepth depth, Seq<DocumentLayer> layers, PixelReader merged) => (Depth, Layers, Merged) = (depth, layers, merged);

        [Description("Layers of a TIFF or a PSD with the merged picture")]
        public static IO<Document> Read(ImageLocation file)
            => Open(file, image => image.Document.Bind(found => IO.lift(found.ToFin(Fault.Of(ImagingReason.Missing, file.Name))))
                .Bind(static held => held.Merged.Cut().Map(merged => new Document(held.Depth, held.Layers, merged))));

        public static IO<Document> From(OutputDepth depth, Seq<DocumentLayer> layers, Func<Picture, PixelExtent, IO<PixelFrame>> render) => Documents.From(depth, layers, render);
    }

    public sealed record Dng(PixelReader Pixels, string CameraModel, Option<float> Exposure, Option<UnitsNet.Length> FocalLength, Option<float> Aperture) : PictureFile;

    // --- [CAPACITY]

    public ImageFormat Format => Stored.Format;

    private (ImageFormat Format, OutputDepth Depth, Seq<(PixelReader Pixels, ImageFacts Dropped)> Planes) Stored
        => this switch {
            Exr exr => (ImageFormat.Exr, exr.Depth, exr.Layers.Map(static layer => (layer.Pixels,
                (layer.Channels.Names.Count is 4 ? ImageFacts.None : ImageFacts.Alpha) | (layer.Channels.Names.Count is 1 ? ImageFacts.None : ImageFacts.Integers)))),
            Raster raster => (raster.Format, raster.Depth, [(raster.Pixels, raster.Alpha && raster.Depth != OutputDepth.Bit ? ImageFacts.None : ImageFacts.Alpha)]),
            GainMap map => (map.Container, OutputDepth.UInt8, [(map.Pixels, ImageFacts.Alpha)]),
            Separations separations => (ImageFormat.Tiff, separations.Depth, separations.Plates.Map(static plate => (plate.Coverage, ImageFacts.Alpha))),
            Document document => (ImageFormat.Tiff, document.Depth, [(document.Merged, ImageFacts.None)]),
            Dng dng => (ImageFormat.Dng, ImageFormat.Dng.Depths[0], [(dng.Pixels, ImageFacts.Alpha)]),
        };

    private Option<int> Coded => this switch {
        Raster { Format.Lossy: true, Quality: var quality } => quality,
        GainMap map => map.Quality,
        Exr or Raster or Separations or Document or Dng => None,
    };

    [Description("What the picture and its metadata hold that this file cannot keep")]
    public ImageFacts Losses(FileMetadata metadata) {
        (ImageFormat format, OutputDepth depth, Seq<(PixelReader Pixels, ImageFacts Dropped)> planes) = Stored;
        bool unbounded = this is GainMap || depth.Levels.IsNone || (format.Lossy && depth != OutputDepth.UInt8);
        ImageFacts held = (unbounded ? format.Holds | ImageFacts.Unbounded : format.Holds & ~ImageFacts.Unbounded) & (this is GainMap ? ~ImageFormat.Levelled : ~ImageFacts.None);
        return planes.Fold(metadata.Facts & ~held, (lost, plane) => lost | (plane.Pixels.Facts & ~(held & ~plane.Dropped)));
    }

    public static Fin<PictureFile> Of(PixelReader pixels, string path, OutputDepth depth)
        => from format in ImageFormat.Of(path).ToFin(Fault.Of(ImagingReason.UnknownFormat, path))
           from offered in Fault.Unless(format.Depths.Exists(held => held == depth), ImagingReason.Unsupported, depth)
           from file in format switch {
               _ when format == ImageFormat.Exr => Fin.Succ<PictureFile>(new Exr([new(None, pixels, pixels switch {
                   { Integers: true } => ExrChannels.V,
                   { Content: PixelContent.Colors } when !pixels.Facts.HasFlag(ImageFacts.Alpha) => ExrChannels.Rgb,
                   _ => ExrChannels.Rgba,
               })], depth, ExrCompression.Zip, Multipart: false)),
               _ when format == ImageFormat.Dng => Fault.Of(ImagingReason.Missing, nameof(Dng.CameraModel)),
               _ when format.Lossy && depth == OutputDepth.UInt8 && pixels.Content.Encoding.Exists(static encoding => encoding.Transfer is Transfer.Linear)
                   => new GainMap(pixels, format),
               _ => new Raster(pixels, format, depth),
           }
           select file;

    // --- [READING]

    private static readonly Lazy<Option<Seq<string>>> s_imageIO = new(static () => OperatingSystem.IsMacOSVersionAtLeast(26) ? Try.lift(AppleFiles.Extensions).Run().ToOption() : None);

    [SupportedOSPlatformGuard("macos26.0")]
    private static bool HasImageIO => s_imageIO.Value.IsSome;

    [Description("Extensions of the files this system reads")]
    public static FrozenSet<string> Extensions { get; } = (RasterFiles.Extensions + toSeq(ImageFormat.Items).Map(static format => format.Extension)
        + s_imageIO.Value.IfNone([])).ToFrozenSet(StringComparer.OrdinalIgnoreCase);

    [Description("Opens a file on its header alone. Its pixels are read, a region at a time, from the streams it gives until the body ends")]
    public static IO<T> Open<T>(ImageLocation file, Func<OpenedImage, IO<T>> read) => Opened(file, input => Image(input).Bind(read));

    [Description("The file as a picture, opened for each drawing that needs its pixels and read a band at a time. A file written since fails the drawing, and is asked for again")]
    public static IO<Picture> Deferred(ImageLocation file, ImageReading? reading = null) {
        ImageReading asked = reading ?? new();
        return from content in Open(file, image => image.Pixels(asked).Map(static pixels => pixels.Content))
               from key in IO.lift(() => file.Digest(asked))
               select (Picture)new Picture.Image(new PixelSource.Deferred(key, content,
                   IO.lift(() => Fault.Unless(file.Digest(asked) == key, ImagingReason.Mismatch, file.Name)).Bind(_ => Streamed(file, asked))));
    }

    [Description("Pixels of a file that stays open for as long as the scope they are asked for in")]
    internal static IO<PixelReader> Streamed(ImageLocation file, ImageReading reading) => Named(file, Entered(file).Bind(Image).Bind(image => image.Pixels(reading)));

    public static IO<PixelFrame> Read(ImageLocation file, Option<string> layer = default, bool values = false, Option<Rectangle> region = default, bool partial = false)
        => Open(file, image => image.Pixels(new() { Layer = layer, Values = values, Partial = partial }).Bind(pixels => pixels.Cut(region)));

    public static IO<Seq<string>> Layers(ImageLocation file) => Open(file, static image => image.Layers);

    public static IO<FileMetadata> Metadata(ImageLocation file) => Open(file, static image => IO.pure(image.Metadata));

    private static IO<OpenedImage> Image(Input input)
        => (input.Family, input.File.Page) switch {
            (ImageFamily.Pdf, var page) => IO.lift(() => OperatingSystem.IsLinux() || OperatingSystem.IsMacOS() || OperatingSystem.IsWindows() || OperatingSystem.IsBrowser()
                || OperatingSystem.IsAndroidVersionAtLeast(31) || OperatingSystem.IsIOSVersionAtLeast(17, 4) || OperatingSystem.IsMacCatalystVersionAtLeast(17, 4)
                    ? Sheet(input.Bytes, page)
                    : Fin.Fail<(ReadOnlyMemory<byte> Pixels, int Pages)>(Fault.Of(ImagingReason.Unsupported, input.Family)))
                .Bind(sheet => RasterFiles.Image(sheet.Pixels, input.File.Name).Map(image => image with { Pages = IO.pure(sheet.Pages) })),
            (ImageFamily.Tiff, var page) => TiffFiles.Image(input.Bytes, input.File.Name, page),
            (_, not 0) => IO.fail<OpenedImage>(Fault.Of(ImagingReason.NoSamples, input.File)),
            (ImageFamily.Exr, _) => ExrSource.Opened(input.Bytes, input.File.Name, partial: false).Map(static source => source.Image),
            (ImageFamily.Radiance, _) => RadianceFiles.Image(input.Bytes, input.File.Name),
            (ImageFamily.Raster, _) => RasterFiles.Image(input.Bytes, input.File.Name)
                | @catch(Unidentified, _ => Camera(input.Bytes, input.File.Name, RasterFiles.Developed(input.Bytes, input.File.Name))),
        };

    [Description("A picture for ImageIO, which develops what a camera recorded and knows more formats, where the system has it")]
    [SupportedOSPlatform("linux")]
    [SupportedOSPlatform("macos")]
    [SupportedOSPlatform("windows")]
    [SupportedOSPlatform("browser")]
    [SupportedOSPlatform("android31.0")]
    [SupportedOSPlatform("ios17.4")]
    [SupportedOSPlatform("maccatalyst17.4")]
    private static (ReadOnlyMemory<byte> Pixels, int Pages) Sheet(ImageBytes bytes, int page) {
        using Stream document = Reader(bytes);
        using MemoryStream picture = new();
        int pages = Conversion.GetPageCount(document, leaveOpen: true);
        document.Position = 0;
        Conversion.SavePng(picture, document, page, leaveOpen: true);
        return (picture.ToArray(), pages);
    }

    internal static IO<OpenedImage> Camera(ImageBytes bytes, string name, IO<OpenedImage> elsewhere) => HasImageIO ? AppleFiles.Image(bytes, name) : elsewhere;

    public static IO<Seq<FilePath>> Extract(FilePath source, FolderPath root) {
        return (from input in Reading(source.To())
                from digest in ContentDigest.Compute(DigestKind.Xxh128, input)
                from folder in IO.lift(NamePart.From(digest.Hex))
                from paths in IO.liftAsync(env => ZipArchive.CreateAsync(input, ZipArchiveMode.Read, leaveOpen: true, entryNameEncoding: null, env.Token))
                    .Using(archive => toSeq(archive.Entries.Index()).Filter(static row => !row.Item.Name.StartsWith("._", StringComparison.Ordinal)
                            && !row.Item.FullName.StartsWith("__MACOSX/", StringComparison.Ordinal) && Extensions.Contains(Path.GetExtension(row.Item.Name)))
                        .MapM(row => Saved(folder, row.Item, row.Index)))
                select paths).Bracket();

        IO<FilePath> Saved(NamePart folder, ZipArchiveEntry entry, int index)
            => from file in IO.lift(NamePart.From(entry.Name).Bind(name => root.File([folder, NamePart.Ordinal(index), name])))
               from stored in unless(File.Exists(file.To()), FilePublication.Write(file, output => IO.liftAsync(env => entry.OpenAsync(env.Token))
                   .Using(stream => IO.liftAsync(env => stream.CopyToAsync(output, env.Token).ToUnit())), durability: Durability.Atomic)).As()
               select file;
    }

    private static bool Unidentified(Error error) => error.HasException<Egami.UnsupportedFormatException>();

    [Description("Whether no reader here takes a file, or not this kind of it")]
    internal static bool Unread(Error error) => Unidentified(error) || error.HasException<NotSupportedException>();

    internal static bool Thrown(Error error) => error.IsExceptional && !error.HasException<OperationCanceledException>();

    private static IO<FileStream> Reading(string path)
        => use(() => new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16, FileOptions.Asynchronous));

    [Description("A reader of the file with a position of its own")]
    internal static Stream Reader(ImageBytes bytes)
        => bytes switch {
            FileStream file => new FileStream(new SafeFileHandle(file.SafeFileHandle.DangerousGetHandle(), ownsHandle: false), FileAccess.Read, bufferSize: 1 << 16),
            ReadOnlyMemory<byte> data => data.AsStream(),
        };

    private sealed record Input(ImageLocation File, ImageBytes Bytes, ImageFamily Family);

    private static IO<T> Opened<T>(ImageLocation file, Func<Input, IO<T>> read) => Named(file, Entered(file).Bind(read).Bracket());

    private static IO<T> Named<T>(ImageLocation file, IO<T> work)
        => work | @catch(Thrown, error => IO.fail<T>(Fault.Of(
                Unread(error) ? ImagingReason.UnknownFormat : ImagingReason.Unreadable, file.Name, inner: error)));

    private static IO<Input> Entered(ImageLocation file)
        => file.Data.Match(Some: static data => IO.pure<ImageBytes>(data), None: () => Reading(file.Name).Map<ImageBytes>(static opened => opened))
            .Bind(bytes => IO.lift(() => new Input(file, bytes, Family(Reader(bytes)))));

    private static ImageFamily Family(Stream stream) {
        Span<byte> header = stackalloc byte[TiffFiles.HeaderSize];
        ReadOnlySpan<byte> held = header[..stream.ReadAtLeast(header, header.Length, throwOnEndOfStream: false)];
        return held.StartsWith("%PDF-"u8) ? ImageFamily.Pdf : ExrFile.IsExr(held) ? ImageFamily.Exr : TiffFiles.Detected(held) ? ImageFamily.Tiff : RadianceFiles.Detected(held) ? ImageFamily.Radiance : ImageFamily.Raster;
    }

    // --- [WRITING]

    public IO<Unit> Write(FileMetadata metadata, Stream stream) {
        (ImageFormat format, OutputDepth depth, _) = Stored;
        return IO.lift(Fault.Unless(format.Depths.Exists(offered => offered == depth), ImagingReason.Unsupported, depth)
                .Bind(_ => Fault.Unless(Coded.ForAll(static quality => quality >= ImageFormat.Qualities.Low && quality <= ImageFormat.Qualities.High), ImagingReason.Range, Coded)))
            .Bind(_ => this switch {
                Exr exr => ExrOutput.Write(exr, metadata, stream),
                Raster raster when format == ImageFormat.Tiff => TiffFiles.Written(raster, metadata, stream),
                Raster raster when format == ImageFormat.Radiance => RadianceFiles.Written(raster, metadata, stream),
                Raster raster => RasterFiles.Written(raster, metadata, stream),
                GainMap map => RasterFiles.Written(map, metadata, stream),
                Separations separations => TiffFiles.Written(separations, metadata, stream),
                Document document => Documents.Written(document, metadata, stream),
                Dng dng => TiffFiles.Written(dng, metadata, stream),
            })
            | @catch(static error => error.HasException<SixLabors.ImageSharp.ImageFormatException>() || error.HasException<Egami.EgamiException>(),
                error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, format, inner: error)));
    }

    public IO<Unit> Save(string path, FileMetadata metadata)
        => IO.lift(FilePath.From(Path.GetFullPath(path))).Bind(target => FilePublication.Write(target, stream => Write(metadata, stream))).Map(static _ => unit);

    internal static IO<Unit> Sent(Stream stream, byte[] data) => IO.liftVAsync(environment => stream.WriteAsync(data, environment.Token).ToUnit());
}
