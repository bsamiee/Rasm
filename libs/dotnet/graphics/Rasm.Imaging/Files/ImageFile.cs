using System.Collections.Generic;
using System.Drawing;
using System.IO.Compression;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using TinyEXR;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ImageFamily { Exr, Tiff, Radiance, Jpeg, Raster }

internal readonly union ImageBytes(FileStream, ReadOnlyMemory<byte>);

public sealed record InkPlate(string Ink, PixelStream Coverage);

public closed record ImageFile {
    public sealed record Exr(Seq<ExrLayer<PixelStream>> Layers, OutputDepth Depth, ExrCompression Compression, bool Multipart) : ImageFile {
        public new Seq<ExrLayer<PixelStream>> Layers { get; init; } = Layers;

        public Map<string, string> Fields { get; init; }
        public Seq<HeaderAttribute> Attributes { get; init; }
        public Point DisplayOrigin { get; init; }
        public Option<ExrTiles> Tiles { get; init; }

        public static IO<T> Open<T>(string path, Func<ExrSource, IO<T>> read)
            => Opened(path, input => input.Family is ImageFamily.Exr ? ExrSource.Open(input.Bytes, read) : IO.fail<T>(Fault.Of(ImagingReason.UnknownFormat, path)));

        public IO<Unit> Write(FileMetadata metadata, Stream stream, Func<Func<int, PixelStream, IO<Unit>>, IO<Unit>> produce) => ExrOutput.Write(this, metadata, stream, produce);
    }

    public sealed record Tiff(PixelStream Pixels, OutputDepth Depth, bool Alpha) : ImageFile;

    public sealed record Separations(Seq<InkPlate> Plates, OutputDepth Depth) : ImageFile {
        public Option<ReadOnlyMemory<byte>> Profile { get; init; }
    }

    public sealed record Document : ImageFile {
        public OutputDepth Depth { get; }
        public new Seq<DocumentLayer> Layers { get; }
        public PixelFrame Merged { get; }

        public static Seq<OutputDepth> Depths { get; } = ImageFormat.Tiff.Depths.Filter(Documents.Keys.ContainsKey).Strict();

        internal Document(OutputDepth depth, Seq<DocumentLayer> layers, PixelFrame merged) => (Depth, Layers, Merged) = (depth, layers, merged);

        public static IO<Document> Read(string path) => Opened(path, static input => input.Family is ImageFamily.Tiff
            ? Documents.Read(input.Stream, input.Name) : IO.fail<Document>(Fault.Of(ImagingReason.Unsupported, input.Name)));

        public static IO<Seq<DocumentLayerSource>> Sources(string path)
            => Opened(path, static input => input.Family is ImageFamily.Tiff ? Documents.Sources(input.Stream, input.Name) : IO.pure(Seq<DocumentLayerSource>()));

        public static IO<Document> From(OutputDepth depth, Seq<DocumentLayer> layers, Func<Picture, PixelExtent, IO<PixelFrame>> render) => Documents.From(depth, layers, render);
    }

    public sealed record Dng(PixelStream Pixels, string CameraModel, Option<float> Exposure, Option<UnitsNet.Length> FocalLength, Option<float> Aperture) : ImageFile;

    public sealed record Png(PixelStream Pixels, OutputDepth Depth, bool Alpha) : ImageFile;

    public sealed record Jpeg(PixelStream Pixels, JpegCodec Codec) : ImageFile;

    public sealed record Heic(PixelStream Pixels, OutputDepth Depth, int Quality) : ImageFile;

    public sealed record GainMap(PixelStream Pixels, ImageFormat Container, int Quality) : ImageFile;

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
            GainMap map => (map.Container, map.Container.Depths[0], [(map.Pixels, ImageFacts.Alpha)]),
            Radiance radiance => (ImageFormat.Radiance, ImageFormat.Radiance.Depths[0], [(radiance.Pixels, ImageFacts.Alpha)]),
            Bmp bmp => (ImageFormat.Bmp, ImageFormat.Bmp.Depths[0], [(bmp.Pixels, Dropped(bmp.Alpha))]),
            Targa targa => (ImageFormat.Targa, ImageFormat.Targa.Depths[0], [(targa.Pixels, Dropped(targa.Alpha))]),
        };

    private static ImageFacts Dropped(bool alpha) => alpha ? ImageFacts.None : ImageFacts.Alpha;

    public ImageFacts Losses(FileMetadata metadata) {
        (ImageFormat format, OutputDepth depth, Seq<(PixelStream Pixels, ImageFacts Dropped)> planes) = Stored;
        ImageFacts held = this is GainMap || (this is Heic && depth == OutputDepth.UInt10) ? format.Holds | ImageFacts.Unbounded
            : depth.Levels.IsSome ? format.Holds & ~ImageFacts.Unbounded : format.Holds;
        return planes.Fold(metadata.Facts & ~held, (lost, plane) => lost | (plane.Pixels.Facts & ~(held & ~plane.Dropped)));
    }

    public static Fin<ImageFile> Of(PixelStream pixels, string path, OutputDepth depth)
        => from format in ImageFormat.Of(path).ToFin(Fault.Of(ImagingReason.UnknownFormat, path))
           from offered in Fault.Unless(format.Depths.Exists(held => held == depth), ImagingReason.Unsupported, depth)
           from file in format.Switch<(PixelStream Pixels, OutputDepth Depth, bool Alpha), Fin<ImageFile>>(
               (pixels, depth, pixels.Facts.HasFlag(ImageFacts.Alpha)),
               exr: static state => new Exr([new(None, state.Pixels, state.Pixels switch {
                   { Integers: true } => ExrChannels.V,
                   { Content: PixelContent.Colors } when !state.Alpha => ExrChannels.Rgb,
                   _ => ExrChannels.Rgba,
               })], state.Depth, ExrCompression.Zip, Multipart: false),
               tiff: static state => new Tiff(state.Pixels, state.Depth, state.Alpha),
               png: static state => new Png(state.Pixels, state.Depth, state.Alpha),
               jpeg: static state => new Jpeg(state.Pixels, JpegCodec.Default),
               radiance: static state => new Radiance(state.Pixels),
               heic: static state => new Heic(state.Pixels, state.Depth, JpegCodec.Default.Quality),
               dng: static _ => Fault.Of(ImagingReason.Missing, nameof(Dng.CameraModel)),
               bmp: static state => new Bmp(state.Pixels, state.Alpha),
               targa: static state => new Targa(state.Pixels, state.Alpha, RunLength: true))
           select file;

    // --- [READING]

    private static readonly Lazy<bool> s_imageIO = new(static () => OperatingSystem.IsMacOSVersionAtLeast(26) && Try.lift(AppleFiles.Extensions).Run().IsSucc);

    [SupportedOSPlatformGuard("macos26.0")]
    private static bool HasImageIO => s_imageIO.Value;

    public static FrozenSet<string> Extensions { get; } = RasterFiles.Extensions.Concat(ImageFormat.Items.Where(static format => format != ImageFormat.Heic).Select(static format => format.Extension))
        .Concat(HasImageIO ? AppleFiles.Extensions() : []).ToFrozenSet(StringComparer.OrdinalIgnoreCase);

    public static IO<PixelFrame> Read(string path, Option<string> layer = default, bool values = false, Option<Rectangle> region = default)
        => Opened(path, input => Decoded(input, layer, values, region));

    public static IO<PixelFrame> Read(ReadOnlyMemory<byte> data, string name, Option<string> layer = default, bool values = false, Option<Rectangle> region = default)
        => Opened(name, IO.pure<ImageBytes>(data), input => Decoded(input, layer, values, region));

    public static IO<Seq<string>> Layers(string path) => Opened(path, Named);

    public static IO<Seq<string>> Layers(ReadOnlyMemory<byte> data, string name) => Opened(name, IO.pure<ImageBytes>(data), Named);

    public static IO<FileMetadata> Metadata(string path) => Opened(path, Described);

    public static IO<FileMetadata> Metadata(ReadOnlyMemory<byte> data, string name) => Opened(name, IO.pure<ImageBytes>(data), Described);

    private static IO<PixelFrame> Decoded(Input input, Option<string> layer, bool values, Option<Rectangle> region)
        => (input.Family, layer) switch {
            (ImageFamily.Exr, _) => ExrSource.Open(input.Bytes, file => file.Read(layer, region)).Map(frame => values ? frame.As(new PixelContent.Values()) : frame),
            (ImageFamily.Tiff, { IsSome: true }) => TiffFiles.Named(input.Stream, input.Name, layer, region),
            (_, { IsSome: true }) => IO.fail<PixelFrame>(Fault.Of(ImagingReason.NoSamples, layer)),
            (ImageFamily.Tiff, _) => TiffFiles.Decoded(input.Stream, input.Name, values, region),
            (ImageFamily.Radiance, _) => RadianceFiles.Decoded(input.Stream, input.Name)
                .Bind(frame => IO.lift(PixelStream.Cropped(values ? frame.As(new PixelContent.Values()) : frame, region))),
            (ImageFamily.Jpeg or ImageFamily.Raster, _) => Rastered(input, values).Bind(frame => IO.lift(PixelStream.Cropped(frame, region))),
        };

    private static IO<PixelFrame> Rastered(Input input, bool values)
        => (HasImageIO && !values && input.Family is ImageFamily.Jpeg ? AppleFiles.Expanded(input.Bytes, input.Name) : IO.pure(Option<PixelFrame>.None))
            .Bind(expanded => expanded.Match(Some: IO.pure, None: () => RasterFiles.Decoded(input.Stream, input.Name, values: values)))
            | @catch(Unidentified, error => HasImageIO ? AppleFiles.Decoded(input.Bytes, input.Name, values) : IO.fail<PixelFrame>(error));

    private static IO<Seq<string>> Named(Input input)
        => input.Family switch {
            ImageFamily.Exr => ExrSource.Open(input.Bytes, static file => IO.pure(file.Layers)),
            ImageFamily.Tiff => TiffFiles.Names(input.Stream, input.Name),
            ImageFamily.Radiance => IO.pure(Seq<string>()),
            ImageFamily.Jpeg or ImageFamily.Raster => Described(input).Map(static _ => Seq<string>()),
        };

    private static IO<FileMetadata> Described(Input input)
        => input.Family switch {
            ImageFamily.Exr => ExrSource.Open(input.Bytes, static file => IO.pure(file.Metadata)),
            ImageFamily.Tiff => RasterFiles.Described(input.Stream) | @catch(Thrown, _ => TiffFiles.Described(input.Stream, input.Name)),
            ImageFamily.Radiance => RadianceFiles.Described(input.Stream, input.Name),
            ImageFamily.Jpeg or ImageFamily.Raster => RasterFiles.Described(input.Stream)
                | @catch(Unidentified, error => HasImageIO ? AppleFiles.Described(input.Bytes, input.Name) : IO.fail<FileMetadata>(error)),
        };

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

    private static bool Unidentified(Error error) => error.HasException<SixLabors.ImageSharp.UnknownImageFormatException>();

    internal static bool Thrown(Error error) => error.IsExceptional && !error.HasException<OperationCanceledException>();

    private static IO<FileStream> Reading(string path)
        => use(() => new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete, 1 << 16, FileOptions.Asynchronous));

    private sealed record Input(string Name, ImageBytes Bytes, Stream Stream, ImageFamily Family);

    private static IO<T> Opened<T>(string path, Func<Input, IO<T>> read) => Opened(path, Reading(path).Map<ImageBytes>(static file => file), read);

    private static IO<T> Opened<T>(string name, IO<ImageBytes> opened, Func<Input, IO<T>> read)
        => (from bytes in opened
            from stream in use(() => bytes switch { FileStream file => file, ReadOnlyMemory<byte> data => data.AsStream() })
            from family in IO.lift(() => Family(stream))
            from held in read(new Input(name, bytes, stream, family))
            select held).Bracket()
            | @catch(Thrown, error => IO.fail<T>(Fault.Of(
                Unidentified(error) || error.HasException<NotSupportedException>()
                    ? ImagingReason.UnknownFormat : ImagingReason.Unreadable, name, inner: error)));

    private static ImageFamily Family(Stream stream) {
        Span<byte> header = stackalloc byte[TiffFiles.HeaderSize];
        ReadOnlySpan<byte> held = header[..stream.ReadAtLeast(header, header.Length, throwOnEndOfStream: false)];
        stream.Position = 0;
        return ExrFile.IsExr(held) ? ImageFamily.Exr
            : TiffFiles.Detected(held) ? ImageFamily.Tiff
            : RadianceFiles.Detected(held) ? ImageFamily.Radiance
            : held.StartsWith(JpegCodec.Signature) ? ImageFamily.Jpeg : ImageFamily.Raster;
    }

    // --- [WRITING]

    public IO<Unit> Write(FileMetadata metadata, Stream stream) {
        (ImageFormat format, OutputDepth depth, _) = Stored;
        return IO.lift(Fault.Unless(format.Depths.Exists(offered => offered == depth), ImagingReason.Unsupported, depth))
            .Bind(_ => this switch {
                Exr exr => ExrOutput.Write(exr, metadata, stream),
                Tiff tiff => TiffFiles.Written(tiff, metadata, stream),
                Separations separations => TiffFiles.Written(separations, metadata, stream),
                Document document => Documents.Written(document, metadata, stream),
                Dng dng => TiffFiles.Written(dng, metadata, stream),
                Png png => PngFiles.Written(png, metadata, stream),
                Jpeg jpeg => RasterFiles.Written(jpeg, metadata, stream),
                Heic heic => HasImageIO ? AppleFiles.Written(heic, metadata, stream) : IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, format)),
                GainMap map => HasImageIO ? AppleFiles.Written(map, metadata, stream) : IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, format)),
                Radiance radiance => RadianceFiles.Written(radiance, metadata, stream),
                Bmp bmp => RasterFiles.Written(bmp, metadata, stream),
                Targa targa => RasterFiles.Written(targa, metadata, stream),
            })
            | @catch(static error => error.HasException<SixLabors.ImageSharp.ImageFormatException>(),
                error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, format, inner: error)));
    }

    internal static IO<Unit> Sent(Stream stream, byte[] data) => IO.liftVAsync(environment => stream.WriteAsync(data, environment.Token).ToUnit());
}
