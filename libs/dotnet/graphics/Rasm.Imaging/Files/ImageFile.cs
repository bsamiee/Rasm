using System.ComponentModel;
using System.Drawing;
using System.IO.Compression;
using System.IO.Hashing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Microsoft.Win32.SafeHandles;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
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
            .Optional(Data.IsSome ? None : FileGeneration.At(Name), static (digest, stamp) => digest.Integer(stamp.Length).Integer(stamp.Created.Ticks).Integer(stamp.Written.Ticks))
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

[Description("An open picture file. Its header is read, and its pixels are as regions of a stream are asked for")]
public sealed record OpenedImage(FileMetadata Metadata, IO<Seq<string>> Layers, Func<ImageReading, IO<PixelStream>> Pixels) {
    public IO<int> Pages { get; init; } = IO.pure(1);

    [Description("What a standard display shows of a file whose gain map reaches further")]
    public Option<IO<PixelStream>> Standard { get; init; }

    [Description("An image whose file holds one picture alone, with no layer to ask for")]
    internal static OpenedImage Flat(FileMetadata metadata, Func<ImageReading, IO<PixelStream>> pixels)
        => new(metadata, IO.pure(Seq<string>()), reading => reading.Layer.Match(Some: static layer => IO.fail<PixelStream>(Fault.Of(ImagingReason.NoSamples, layer)), None: () => pixels(reading)));

    [Description("This picture as another kind of file, by the extension of its name. Losses of that file says what it cannot keep")]
    public IO<ImageFile> Converted(string path, OutputDepth depth, ImageReading? reading = null)
        => from pixels in Pixels(reading ?? new())
           from file in IO.lift(ImageFile.Of(pixels, path, depth))
           from standard in file is ImageFile.GainMap ? Standard.Traverse(static held => held).As() : IO.pure(Option<PixelStream>.None)
           select file is ImageFile.GainMap map ? map with { Standard = standard } : file;

    public IO<Unit> Save(string path, OutputDepth depth) => Converted(path, depth).Bind(file => file.Save(path, Metadata));
}

internal enum ImageFamily { Exr, Tiff, Radiance, Raster }

internal readonly union ImageBytes(FileStream, ReadOnlyMemory<byte>);

public sealed record InkPlate(string Ink, PixelStream Coverage);

public closed record ImageFile {
    public sealed record Exr(Seq<ExrLayer<PixelStream>> Layers, OutputDepth Depth, ExrCompression Compression, bool Multipart) : ImageFile {
        public new Seq<ExrLayer<PixelStream>> Layers { get; init; } = Layers;

        public Map<string, string> Fields { get; init; }
        public Seq<HeaderAttribute> Attributes { get; init; }
        public Point DisplayOrigin { get; init; }
        public Option<ExrTiles> Tiles { get; init; }

        [Description("Opens a file whose planes, tiles or levels a caller chooses itself. Partial takes what a damaged or unfinished one holds")]
        public static IO<T> Open<T>(ImageLocation file, Func<ExrSource, IO<T>> read, bool partial = false)
            => Opened(file, input => input.Family is ImageFamily.Exr
                ? ExrSource.Opened(input.Bytes, file.Name, partial).Bind(read) : IO.fail<T>(Fault.Of(ImagingReason.UnknownFormat, file.Name)));

        public IO<Unit> Write(FileMetadata metadata, Stream stream, Func<Func<int, PixelStream, IO<Unit>>, IO<Unit>> produce) => ExrOutput.Write(this, metadata, stream, produce);
    }

    public sealed record Tiff(PixelStream Pixels, OutputDepth Depth, bool Alpha) : ImageFile;

    public sealed record Separations(Seq<InkPlate> Plates, OutputDepth Depth) : ImageFile {
        public Option<ReadOnlyMemory<byte>> Profile { get; init; }
    }

    public sealed record Document : ImageFile {
        public OutputDepth Depth { get; }
        public new Seq<DocumentLayer> Layers { get; }
        [Description("What the visible layers show together")]
        public PixelStream Merged { get; }

        public static Seq<OutputDepth> Depths { get; } = ImageFormat.Tiff.Depths.Filter(Documents.Keys.ContainsKey).Strict();

        internal Document(OutputDepth depth, Seq<DocumentLayer> layers, PixelStream merged) => (Depth, Layers, Merged) = (depth, layers, merged);

        public static IO<Document> Read(ImageLocation file) => Opened(file, static input => input.Family is ImageFamily.Tiff
            ? Documents.Read(Reader(input.Bytes), input.File.Name) : IO.fail<Document>(Fault.Of(ImagingReason.Unsupported, input.File.Name)));

        public static IO<Seq<DocumentLayerSource>> Sources(ImageLocation file)
            => Opened(file, static input => input.Family is ImageFamily.Tiff ? Documents.Sources(Reader(input.Bytes), input.File.Name) : IO.pure(Seq<DocumentLayerSource>()));

        public static IO<Document> From(OutputDepth depth, Seq<DocumentLayer> layers, Func<Picture, PixelExtent, IO<PixelFrame>> render) => Documents.From(depth, layers, render);
    }

    public sealed record Dng(PixelStream Pixels, string CameraModel, Option<float> Exposure, Option<UnitsNet.Length> FocalLength, Option<float> Aperture) : ImageFile;

    public sealed record Png(PixelStream Pixels, OutputDepth Depth, bool Alpha) : ImageFile;

    public sealed record Jpeg(PixelStream Pixels, JpegCodec Codec) : ImageFile;

    public sealed record Heic(PixelStream Pixels, OutputDepth Depth, int Quality) : ImageFile;

    public sealed record Avif(PixelStream Pixels, OutputDepth Depth, bool Alpha, int Quality) : ImageFile;

    [Description("A picture for standard displays with a map that expands it to the light it was made from")]
    public sealed record GainMap(PixelStream Pixels, ImageFormat Container, int Quality) : ImageFile {
        [Description("What a standard display shows. Omit to tone map the light")]
        public Option<PixelStream> Standard { get; init; }
    }

    public sealed record Radiance(PixelStream Pixels) : ImageFile;

    public sealed record Bmp(PixelStream Pixels, bool Alpha) : ImageFile;

    public sealed record Targa(PixelStream Pixels, bool Alpha, bool RunLength) : ImageFile;

    // --- [CAPACITY]

    public ImageFormat Format => Stored.Format;

    private (ImageFormat Format, OutputDepth Depth, Seq<(PixelStream Pixels, ImageFacts Dropped)> Planes) Stored
        => this switch {
            Exr exr => (ImageFormat.Exr, exr.Depth, exr.Layers.Map(static layer => (layer.Pixels,
                (layer.Channels.Names.Count is 4 ? ImageFacts.None : ImageFacts.Alpha) | (layer.Channels.Names.Count is 1 ? ImageFacts.None : ImageFacts.Integers)))),
            Tiff tiff => (ImageFormat.Tiff, tiff.Depth, [(tiff.Pixels, Dropped(tiff.Alpha && tiff.Depth != OutputDepth.Bit))]),
            Separations separations => (ImageFormat.Tiff, separations.Depth, separations.Plates.Map(static plate => (plate.Coverage, ImageFacts.Alpha))),
            Document document => (ImageFormat.Tiff, document.Depth, [(document.Merged, ImageFacts.None)]),
            Dng dng => (ImageFormat.Dng, ImageFormat.Dng.Depths[0], [(dng.Pixels, ImageFacts.Alpha)]),
            Png png => (ImageFormat.Png, png.Depth, [(png.Pixels, Dropped(png.Alpha))]),
            Jpeg jpeg => (ImageFormat.Jpeg, ImageFormat.Jpeg.Depths[0], [(jpeg.Pixels, ImageFacts.Alpha)]),
            Heic heic => (ImageFormat.Heic, heic.Depth, [(heic.Pixels, ImageFacts.Alpha)]),
            Avif avif => (ImageFormat.Avif, avif.Depth, [(avif.Pixels, Dropped(avif.Alpha))]),
            GainMap map => (map.Container, map.Container.Depths[0], [(map.Pixels, ImageFacts.Alpha)]),
            Radiance radiance => (ImageFormat.Radiance, ImageFormat.Radiance.Depths[0], [(radiance.Pixels, ImageFacts.Alpha)]),
            Bmp bmp => (ImageFormat.Bmp, ImageFormat.Bmp.Depths[0], [(bmp.Pixels, Dropped(bmp.Alpha))]),
            Targa targa => (ImageFormat.Targa, ImageFormat.Targa.Depths[0], [(targa.Pixels, Dropped(targa.Alpha))]),
        };

    private static ImageFacts Dropped(bool alpha) => alpha ? ImageFacts.None : ImageFacts.Alpha;

    private Option<int> Coded => this switch { Heic heic => heic.Quality, Avif avif => avif.Quality, GainMap map => map.Quality, _ => None };

    [Description("What the picture and its metadata hold that this file cannot keep")]
    public ImageFacts Losses(FileMetadata metadata) {
        (ImageFormat format, OutputDepth depth, Seq<(PixelStream Pixels, ImageFacts Dropped)> planes) = Stored;
        ImageFacts held = this switch {
            GainMap => (format.Holds | ImageFacts.Unbounded) & ~ImageFormat.Levelled,
            Heic when depth == OutputDepth.UInt10 => format.Holds | ImageFacts.Unbounded,
            _ => depth.Levels.IsSome ? format.Holds & ~ImageFacts.Unbounded : format.Holds,
        };
        return planes.Fold(metadata.Facts & ~held, (lost, plane) => lost | (plane.Pixels.Facts & ~(held & ~plane.Dropped)));
    }

    public static Fin<ImageFile> Of(PixelStream pixels, string path, OutputDepth depth)
        => from format in ImageFormat.Of(path).ToFin(Fault.Of(ImagingReason.UnknownFormat, path))
           from offered in Fault.Unless(format.Depths.Exists(held => held == depth), ImagingReason.Unsupported, depth)
           let quality = JpegCodec.Default.Quality
           let expands = depth == OutputDepth.UInt8 && pixels.Content.Encoding.Exists(static encoding => encoding.Transfer is Transfer.Linear)
           from file in format.Switch<(PixelStream Pixels, OutputDepth Depth, bool Alpha, bool Expands, int Quality), Fin<ImageFile>>(
               (pixels, depth, pixels.Facts.HasFlag(ImageFacts.Alpha), expands, quality),
               exr: static state => new Exr([new(None, state.Pixels, state.Pixels switch {
                   { Integers: true } => ExrChannels.V,
                   { Content: PixelContent.Colors } when !state.Alpha => ExrChannels.Rgb,
                   _ => ExrChannels.Rgba,
               })], state.Depth, ExrCompression.Zip, Multipart: false),
               tiff: static state => new Tiff(state.Pixels, state.Depth, state.Alpha),
               png: static state => new Png(state.Pixels, state.Depth, state.Alpha),
               jpeg: static state => state.Expands ? new GainMap(state.Pixels, ImageFormat.Jpeg, state.Quality) : new Jpeg(state.Pixels, JpegCodec.Default),
               radiance: static state => new Radiance(state.Pixels),
               heic: static state => state.Expands ? new GainMap(state.Pixels, ImageFormat.Heic, state.Quality) : new Heic(state.Pixels, state.Depth, state.Quality),
               avif: static state => new Avif(state.Pixels, state.Depth, state.Alpha, state.Quality),
               dng: static _ => Fault.Of(ImagingReason.Missing, nameof(Dng.CameraModel)),
               bmp: static state => new Bmp(state.Pixels, state.Alpha),
               targa: static state => new Targa(state.Pixels, state.Alpha, RunLength: true))
           select file;

    // --- [READING]

    private static readonly Lazy<Option<Seq<string>>> s_imageIO = new(static () => OperatingSystem.IsMacOSVersionAtLeast(26) ? Try.lift(AppleFiles.Extensions).Run().ToOption() : None);

    [SupportedOSPlatformGuard("macos26.0")]
    private static bool HasImageIO => s_imageIO.Value.IsSome;

    [Description("Extensions of the files this system reads")]
    public static FrozenSet<string> Extensions { get; } = (RasterFiles.Extensions + toSeq(ImageFormat.Items).Filter(static format => format != ImageFormat.Heic).Map(static format => format.Extension)
        + s_imageIO.Value.IfNone([])).ToFrozenSet(StringComparer.OrdinalIgnoreCase);

    [Description("Opens a file on its header alone. Its pixels are read, a region at a time, from the streams it gives until the body ends")]
    public static IO<T> Open<T>(ImageLocation file, Func<OpenedImage, IO<T>> read) => Opened(file, input => Image(input).Bind(read));

    [Description("The file as a picture, opened for each drawing that needs its pixels and read a band at a time. A file written since fails the drawing, and is asked for again")]
    public static IO<Picture> Deferred(ImageLocation file, ImageReading? reading = null) {
        ImageReading asked = reading ?? new();
        return from content in Open(file, image => image.Pixels(asked).Map(static pixels => pixels.Content))
               from key in IO.lift(() => file.Digest(asked))
               select (Picture)new Picture.Image(new ImageSource.Deferred(key, content,
                   IO.lift(() => Fault.Unless(file.Digest(asked) == key, ImagingReason.Mismatch, file.Name)).Bind(_ => Streamed(file, asked))));
    }

    [Description("Pixels of a file that stays open for as long as the scope they are asked for in")]
    internal static IO<PixelStream> Streamed(ImageLocation file, ImageReading reading) => Named(file, Entered(file).Bind(Image).Bind(image => image.Pixels(reading)));

    public static IO<PixelFrame> Read(ImageLocation file, Option<string> layer = default, bool values = false, Option<Rectangle> region = default, bool partial = false)
        => Open(file, image => image.Pixels(new() { Layer = layer, Values = values, Partial = partial }).Bind(pixels => pixels.Cut(region)));

    public static IO<Seq<string>> Layers(ImageLocation file) => Open(file, static image => image.Layers);

    public static IO<FileMetadata> Metadata(ImageLocation file) => Open(file, static image => IO.pure(image.Metadata));

    private static IO<OpenedImage> Image(Input input)
        => (input.Family, input.File.Page) switch {
            (ImageFamily.Tiff, var page) => TiffFiles.Image(input.Bytes, input.File.Name, page),
            (_, not 0) => IO.fail<OpenedImage>(Fault.Of(ImagingReason.NoSamples, input.File)),
            (ImageFamily.Exr, _) => ExrSource.Opened(input.Bytes, input.File.Name, partial: false).Map(static source => source.Image),
            (ImageFamily.Radiance, _) => RadianceFiles.Image(input.Bytes, input.File.Name),
            (ImageFamily.Raster, _) => RasterFiles.Image(input.Bytes, input.File.Name) | @catch(Unidentified, error => Camera(input.Bytes, input.File.Name, error)),
        };

    [Description("A picture ImageIO alone decodes: HEIC, or what a camera sensor recorded. Metadata read without it is known on every system")]
    internal static IO<OpenedImage> Camera(ImageBytes bytes, string name, Error refused, Option<FileMetadata> metadata = default)
        => HasImageIO ? AppleFiles.Image(bytes, name, metadata)
            : IO.lift(metadata.ToFin(refused).Map(held => OpenedImage.Flat(held, _ => IO.fail<PixelStream>(refused))));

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
                Unidentified(error) || error.HasException<NotSupportedException>()
                    ? ImagingReason.UnknownFormat : ImagingReason.Unreadable, file.Name, inner: error)));

    private static IO<Input> Entered(ImageLocation file)
        => from bytes in file.Data.Match(Some: static data => IO.pure<ImageBytes>(data), None: () => Reading(file.Name).Map<ImageBytes>(static opened => opened))
           from family in IO.lift(() => Family(Reader(bytes)))
           select new Input(file, bytes, family);

    private static ImageFamily Family(Stream stream) {
        Span<byte> header = stackalloc byte[TiffFiles.HeaderSize];
        ReadOnlySpan<byte> held = header[..stream.ReadAtLeast(header, header.Length, throwOnEndOfStream: false)];
        return ExrFile.IsExr(held) ? ImageFamily.Exr : TiffFiles.Detected(held) ? ImageFamily.Tiff : RadianceFiles.Detected(held) ? ImageFamily.Radiance : ImageFamily.Raster;
    }

    // --- [WRITING]

    public IO<Unit> Write(FileMetadata metadata, Stream stream) {
        (ImageFormat format, OutputDepth depth, _) = Stored;
        return IO.lift(Fault.Unless(format.Depths.Exists(offered => offered == depth), ImagingReason.Unsupported, depth)
                .Bind(_ => Fault.Unless(Coded.ForAll(static quality => quality >= JpegCodec.Qualities.Low && quality <= JpegCodec.Qualities.High), ImagingReason.Range, Coded)))
            .Bind(_ => this switch {
                Exr exr => ExrOutput.Write(exr, metadata, stream),
                Tiff tiff => TiffFiles.Written(tiff, metadata, stream),
                Separations separations => TiffFiles.Written(separations, metadata, stream),
                Document document => Documents.Written(document, metadata, stream),
                Dng dng => TiffFiles.Written(dng, metadata, stream),
                Png png => RasterFiles.Written(png, metadata, stream),
                Jpeg jpeg => RasterFiles.Written(jpeg, metadata, stream),
                Heic heic => HasImageIO ? AppleFiles.Written(heic, metadata, stream) : IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, format)),
                Avif avif => RasterFiles.Written(avif, metadata, stream),
                GainMap map when format == ImageFormat.Jpeg => RasterFiles.Written(map, metadata, stream),
                GainMap map => HasImageIO && format == ImageFormat.Heic ? AppleFiles.Written(map, metadata, stream) : IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, format)),
                Radiance radiance => RadianceFiles.Written(radiance, metadata, stream),
                Bmp bmp => RasterFiles.Written(bmp, metadata, stream),
                Targa targa => RasterFiles.Written(targa, metadata, stream),
            })
            | @catch(static error => error.HasException<SixLabors.ImageSharp.ImageFormatException>() || error.HasException<Egami.EgamiException>(),
                error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, format, inner: error)));
    }

    public IO<Unit> Save(string path, FileMetadata metadata)
        => IO.lift(FilePath.From(Path.GetFullPath(path))).Bind(target => FilePublication.Write(target, stream => Write(metadata, stream))).Map(static _ => unit);

    internal static IO<Unit> Sent(Stream stream, byte[] data) => IO.liftVAsync(environment => stream.WriteAsync(data, environment.Token).ToUnit());
}
