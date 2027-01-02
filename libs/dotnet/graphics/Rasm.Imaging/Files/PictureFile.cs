using System.Drawing;
using System.IO.Compression;
using System.IO.Hashing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Egami.Formats.Extended.Raw;
using Microsoft.Win32.SafeHandles;
using PDFtoImage;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using SixLabors.ImageSharp.Formats.Tiff;
using SixLabors.ImageSharp.PixelFormats;
using SkiaSharp;
using TinyEXR;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ImageLocation(string Name, Option<ReadOnlyMemory<byte>> Data = default) {
    public int Page { get; init; }
    public bool ApplyOrientation { get; init; } = true;
    public Option<PlaneRole> Auxiliary { get; init; }
    public Option<RawReaderOptions> Development { get; init; }
    public Option<RenderOptions> Pdf { get; init; }

    public ImageLocation(string name, ReadOnlyMemory<byte> data) : this(name, Some(data)) { }

    internal UInt128 Digest(ImageReading reading)
        => new XxHash128().Text(Name).Integer(Page).Flag(reading.Values).Flag(reading.Partial)
            .Flag(ApplyOrientation).Optional(Auxiliary, static (digest, plane) => digest.Text(plane.ToString()))
            .Optional(Pdf, static (digest, sheet) => digest.Bytes(System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(sheet)))
            .Optional(Development, static (digest, raw) => digest.Bytes(System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(raw with { ConvertColorTo = null }))
                .Optional(Optional(raw.ConvertColorTo), static (hash, profile) => hash.Bytes(profile.ToIcc())))
            .Optional(reading.Layer, static (digest, layer) => digest.Text(layer))
            .Optional(Data, static (digest, data) => digest.Bytes(data.Span))
            .Optional(Data.IsSome ? None : FileStamp.At(Name), static (digest, stamp) => stamp.AppendDigest(digest))
            .GetCurrentHashAsUInt128();

    public static implicit operator ImageLocation(string path) => new(path);
}

public sealed record ImageReading {
    public Option<string> Layer { get; init; }
    public bool Values { get; init; }
    public bool Partial { get; init; }
}

public sealed record EmbeddedGainMap(PixelFrame Samples, Color.Views.GainMap Settings, bool UsesBaseColorSpace, Option<Gamut> AlternateGamut) {
    public Fin<Picture> Decode(PixelFrame basis, float displayHeadroom)
        => from encoding in basis.Content.Encoding.ToFin(Fault.Of(ImagingReason.Unsupported, basis.Content))
           from gamut in (UsesBaseColorSpace ? Some(encoding.Gamut) : AlternateGamut).ToFin(Fault.Of(ImagingReason.Missing, nameof(AlternateGamut)))
           from shown in Settings.Decode(Picture.Of(basis.Rebased(), ColorEncoding.Linear(gamut)), Picture.Of(Samples), displayHeadroom, basis.Size, Some((basis.Extent, basis.Origin)))
           select shown;
}

public sealed record OpenedImage(FileMetadata Metadata, IO<Seq<string>> Layers, Func<ImageReading, IO<PixelReader>> Pixels) {
    public IO<int> Pages { get; init; } = IO.pure(1);
    public Option<IO<PixelReader>> Standard { get; init; }
    public IO<Option<EmbeddedGainMap>> GainMap { get; init; } = IO.pure(Option<EmbeddedGainMap>.None);
    public IO<Option<PictureFile.Document>> Document { get; init; } = IO.pure(Option<PictureFile.Document>.None);

    internal static OpenedImage Of(FileMetadata metadata, Func<ImageReading, IO<PixelReader>> pixels, Option<IO<Option<(OutputDepth Depth, Seq<DocumentLayer> Layers)>>> layers = default) {
        IO<Option<(OutputDepth Depth, Seq<DocumentLayer> Layers)>> held = layers.IfNone(IO.pure(Option<(OutputDepth Depth, Seq<DocumentLayer> Layers)>.None));
        IO<Seq<DocumentLayer>> stack = held.Map(static found => found.ToSeq().Bind(static row => row.Layers));
        return new(metadata, stack.Map(static layers => layers.Bind(static layer => layer.Names()).Strict()), reading => reading.Layer.Match(
            Some: name => stack.Bind(layers => IO.lift(layers.Bind(static layer => layer.Rasters()).Find(row => string.Equals(row.Layer.Name, name, StringComparison.Ordinal))
                .ToFin(Fault.Of(ImagingReason.NoSamples, name)))).Map(row => reading.Values ? row.Layer.Pixels.As(new PixelContent.Values()) : row.Layer.Pixels),
            None: () => pixels(reading))) {
            Document = held.Bind(found => found.Traverse(row => pixels(new()).Map(merged => new PictureFile.Document(row.Depth, row.Layers, merged))).As()),
        };
    }

    public IO<PictureFile> Converted(string path, OutputDepth depth, ImageReading? reading = null, bool gainMap = false)
        => Pixels(reading ?? new()).Bind(pixels => IO.lift(PictureFile.Of(pixels, path, depth, gainMap))).Bind(file => file is PictureFile.GainMap map
            ? Standard.Traverse(static held => held).As().Map<PictureFile>(standard => map with { Standard = standard })
            : IO.pure(file));

    public IO<Unit> Save(string path, OutputDepth depth, bool gainMap = false) => Converted(path, depth, gainMap: gainMap).Bind(file => file.Save(path, Metadata));
}

internal readonly union ImageBytes(SafeFileHandle, ReadOnlyMemory<byte>) {
    internal long Length => this switch { SafeFileHandle file => RandomAccess.GetLength(file), ReadOnlyMemory<byte> data => data.Length };

    internal Stream Open() => this switch {
        SafeFileHandle file => new FileStream(new SafeFileHandle(file.DangerousGetHandle(), ownsHandle: false), FileAccess.Read, bufferSize: 1 << 16) { Position = 0 },
        ReadOnlyMemory<byte> data => data.AsStream(),
    };

    internal T Read<T>(Func<Stream, T> read) {
        using Stream stream = Open();
        return read(stream);
    }

    internal int Fill(long offset, Span<byte> destination) {
        return this switch {
            ReadOnlyMemory<byte> data => Copied(data.Span[(int)long.Min(offset, data.Length)..], destination),
            SafeFileHandle file => Read(file, offset, destination),
        };

        static int Copied(ReadOnlySpan<byte> held, Span<byte> destination) {
            int count = int.Min(held.Length, destination.Length);
            held[..count].CopyTo(destination);
            return count;
        }

        static int Read(SafeFileHandle file, long offset, Span<byte> destination) {
            int count = 0;
            while (count < destination.Length && RandomAccess.Read(file, destination[count..], offset + count) is > 0 and var read)
                count += read;
            return count;
        }
    }
}

public sealed record InkPlate(string Ink, PixelReader Coverage);

public closed record PictureFile {
    private enum ImageFamily { Exr, Tiff, Pdf, Radiance, Raster }

    private static readonly TiffImageFormatDetector s_tiff = new();

    public sealed record Exr(Seq<ExrLayer<PixelReader>> Layers, OutputDepth Depth, ExrCompression Compression, bool Multipart) : PictureFile {
        public new Seq<ExrLayer<PixelReader>> Layers { get; init; } = Layers;
        public Map<string, string> Fields { get; init; }
        public Seq<HeaderAttribute> Attributes { get; init; }
        public Point DisplayOrigin { get; init; }
        public Option<ExrTiles> Tiles { get; init; }

        public static IO<T> Open<T>(ImageLocation file, Func<ExrSource, IO<T>> read, bool partial = false)
            => Named(file, Entered(file, (bytes, family) => family is ImageFamily.Exr
                ? ExrSource.Opened(bytes, file.Name, partial).Bind(read) : IO.fail<T>(Fault.Of(ImagingReason.UnknownFormat, file.Name))).Bracket());

        public IO<Unit> Write(FileMetadata metadata, Stream stream, Func<Func<int, PixelReader, IO<Unit>>, IO<Unit>> produce) => ExrOutput.Write(this, metadata, stream, produce);
    }

    public sealed record Raster(PixelReader Pixels, ImageFormat Format, OutputDepth Depth) : PictureFile {
        private readonly Option<bool> _alpha;

        public new ImageFormat Format { get; init; } = Format;
        public int Quality { get; init; } = ImageFormat.Quality;
        public JpegColor Color { get; init; } = JpegColor.Ycbcr420;
        public Option<ColorEncoding> Target { get; init; }
        public bool RunLength { get; init; } = true;
        public bool Grayscale { get; init; }
        public Option<BitMiracle.LibTiff.Classic.Compression> TiffCompression { get; init; }

        public bool Alpha { get => _alpha.IfNone(() => Pixels.Facts.HasFlag(ImageFacts.Alpha)); init => _alpha = value; }
    }

    public sealed record GainMap(PixelReader Pixels, ImageFormat Container) : PictureFile {
        public Option<PixelReader> Standard { get; init; }
        public Option<ColorEncoding> Target { get; init; }
        public int Quality { get; init; } = ImageFormat.Quality;
    }

    public sealed record Separations(Seq<InkPlate> Plates, OutputDepth Depth) : PictureFile {
        public Option<ReadOnlyMemory<byte>> Profile { get; init; }
    }

    public sealed record Document : PictureFile {
        public static Seq<OutputDepth> Depths { get; } = ImageFormat.Tiff.Depths.Filter(Documents.Keys.ContainsKey).Strict();

        public OutputDepth Depth { get; }
        public new Seq<DocumentLayer> Layers { get; }
        public PixelReader Merged { get; }

        internal Document(OutputDepth depth, Seq<DocumentLayer> layers, PixelReader merged) => (Depth, Layers, Merged) = (depth, layers, merged);

        public static IO<Document> Read(ImageLocation file)
            => Open(file, image => image.Document.Bind(found => IO.lift(found.ToFin(Fault.Of(ImagingReason.Missing, file.Name))))
                .Bind(static held => held.Merged.Cut().Map(merged => new Document(held.Depth, held.Layers, merged))));

        public static IO<Document> From(OutputDepth depth, Seq<DocumentLayer> layers, Func<Picture, PixelExtent, IO<PixelFrame>> render) => Documents.From(depth, layers, render);
    }

    public sealed record Dng(PixelReader Pixels, string CameraModel, Option<float> Exposure, Option<UnitsNet.Length> FocalLength, Option<float> Aperture) : PictureFile;

    private static readonly Lazy<Option<Seq<string>>> s_imageIO = new(static () => OperatingSystem.IsMacOSVersionAtLeast(26) ? Try.lift(AppleFiles.Extensions).Run().ToOption() : None);

    public static FrozenSet<string> Extensions { get; } = (RasterFiles.Extensions + toSeq(ImageFormat.Items).Map(static format => format.Extension)
        + s_imageIO.Value.IfNone([])).ToFrozenSet(StringComparer.OrdinalIgnoreCase);

    [SupportedOSPlatformGuard("macos26.0")]
    private static bool HasImageIO => s_imageIO.Value.IsSome;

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

    public ImageFacts Losses(FileMetadata metadata) {
        (ImageFormat format, OutputDepth depth, Seq<(PixelReader Pixels, ImageFacts Dropped)> planes) = Stored;
        bool unbounded = this is GainMap || depth.Levels.IsNone || (format.Lossy && depth != OutputDepth.UInt8);
        ImageFacts held = (unbounded ? format.Holds | ImageFacts.Unbounded : format.Holds & ~ImageFacts.Unbounded) & (this is GainMap ? ~ImageFormat.Levelled : ~ImageFacts.None);
        return planes.Fold(metadata.Facts & ~held, (lost, plane) => lost | (plane.Pixels.Facts & ~(held & ~plane.Dropped)));
    }

    public static Fin<PictureFile> Of(PixelReader pixels, string path, OutputDepth depth, bool gainMap = false)
        => from format in ImageFormat.Of(path).ToFin(Fault.Of(ImagingReason.UnknownFormat, path))
           from offered in Fault.Unless(format.Depths.Exists(held => held == depth), ImagingReason.Unsupported, depth)
           from supported in Fault.Unless(!gainMap || (format.Lossy && depth == OutputDepth.UInt8), ImagingReason.Unsupported, (format, depth))
           from file in format switch {
               _ when format == ImageFormat.Exr => Fin.Succ<PictureFile>(new Exr([new(None, pixels, pixels switch {
                   { Integers: true } => ExrChannels.V,
                   { Content: PixelContent.Colors } when !pixels.Facts.HasFlag(ImageFacts.Alpha) => ExrChannels.Rgb,
                   _ => ExrChannels.Rgba,
               })], depth, ExrCompression.Zip, Multipart: false)),
               _ when format == ImageFormat.Dng => Fault.Of(ImagingReason.Missing, nameof(Dng.CameraModel)),
               _ when gainMap => new GainMap(pixels, format),
               _ => new Raster(pixels, format, depth),
           }
           select file;

    // --- [READING]

    public static IO<T> Open<T>(ImageLocation file, Func<OpenedImage, IO<T>> read) => Named(file, Image(file).Bind(read).Bracket());

    public static IO<Picture> Deferred(ImageLocation file, ImageReading? reading = null) {
        ImageReading asked = reading ?? new();
        return from content in Open(file, image => image.Pixels(asked).Map(static pixels => pixels.Content))
               from key in IO.lift(() => file.Digest(asked))
               select (Picture)new Picture.Image(new PixelSource.Deferred(key, content,
                   IO.lift(() => Fault.Unless(file.Digest(asked) == key, ImagingReason.Mismatch, file.Name)).Bind(_ => Streamed(file, asked))));
    }

    internal static IO<PixelReader> Streamed(ImageLocation file, ImageReading reading) => Named(file, Image(file).Bind(image => image.Pixels(reading)));

    public static IO<PixelFrame> Read(ImageLocation file, Option<string> layer = default, bool values = false, Option<Rectangle> region = default, bool partial = false)
        => Open(file, image => image.Pixels(new() { Layer = layer, Values = values, Partial = partial }).Bind(pixels => pixels.Cut(region)));

    public static IO<Seq<string>> Layers(ImageLocation file) => Open(file, static image => image.Layers);

    public static IO<FileMetadata> Metadata(ImageLocation file) => Open(file, static image => IO.pure(image.Metadata));

    private static IO<OpenedImage> Image(ImageLocation file)
        => Entered(file, (bytes, family) => (family, file.Page) switch {
            (ImageFamily.Pdf, var page) => IO.lift(Fin<OpenedImage> () => OperatingSystem.IsLinux() || OperatingSystem.IsMacOS() || OperatingSystem.IsWindows() || OperatingSystem.IsBrowser()
                || OperatingSystem.IsAndroidVersionAtLeast(31) || OperatingSystem.IsIOSVersionAtLeast(17, 4) || OperatingSystem.IsMacCatalystVersionAtLeast(17, 4)
                    ? Sheet(bytes, page, file.Pdf.IfNone(new RenderOptions()))
                    : Fault.Of(ImagingReason.Unsupported, family)),
            (ImageFamily.Tiff or ImageFamily.Raster, 0) when file.Development.IsSome => RasterFiles.Developed(bytes, file.Name, file.Development, file.ApplyOrientation),
            (_, var page) when file.Auxiliary.IsSome => HasImageIO && file.Auxiliary.Exists(static role => role == PlaneRole.Depth || role == PlaneRole.GainMap)
                ? AppleFiles.Image(bytes, file.Name, page, file.ApplyOrientation, file.Auxiliary)
                : IO.fail<OpenedImage>(Fault.Of(ImagingReason.Unsupported, file.Auxiliary)),
            (ImageFamily.Tiff, var page) => TiffFiles.Image(bytes, file.Name, page, file.ApplyOrientation),
            (ImageFamily.Exr, var page) => ExrSource.Opened(bytes, file.Name, partial: false).Bind(source => source.Image(page)),
            (ImageFamily.Radiance, not 0) => IO.fail<OpenedImage>(Fault.Of(ImagingReason.NoSamples, file)),
            (ImageFamily.Radiance, _) => RadianceFiles.Image(bytes, file.Name),
            (_, var page) => RasterFiles.Image(bytes, file.Name, page: page, orient: file.ApplyOrientation)
                | @catch(Unidentified, _ => HasImageIO ? AppleFiles.Image(bytes, file.Name, page, file.ApplyOrientation)
                    : RasterFiles.Developed(bytes, file.Name, orient: file.ApplyOrientation, page: page)),
        });

    [SupportedOSPlatform("linux")]
    [SupportedOSPlatform("macos")]
    [SupportedOSPlatform("windows")]
    [SupportedOSPlatform("browser")]
    [SupportedOSPlatform("android31.0")]
    [SupportedOSPlatform("ios17.4")]
    [SupportedOSPlatform("maccatalyst17.4")]
    private static Fin<OpenedImage> Sheet(ImageBytes bytes, int page, RenderOptions options) {
        using Stream document = bytes.Open();
        int pages = Conversion.GetPageCount(document, leaveOpen: true);
        if (page < 0 || page >= pages) return Fault.Of(ImagingReason.NoSamples, page);
        document.Position = 0;
        using SKBitmap picture = Conversion.ToImage(document, page, leaveOpen: true, options: options);
        PixelContent content = new PixelContent.Colors(picture.AlphaType switch {
            SKAlphaType.Opaque => AlphaConvention.Opaque,
            SKAlphaType.Premul => AlphaConvention.Associated,
            _ => AlphaConvention.Straight,
        }, ColorEncoding.Srgb);
        return from extent in PixelExtent.Validated(picture.Width, picture.Height)
               from frame in picture.ColorType switch {
                   SKColorType.Bgra8888 => Fin.Succ(PixelFrame.From<Bgra32>(picture.GetPixels(), picture.RowBytes, default, extent, extent, content)),
                   SKColorType.Rgba8888 => PixelFrame.From<Rgba32>(picture.GetPixels(), picture.RowBytes, default, extent, extent, content),
                   SKColorType.Gray8 => PixelFrame.From<L8>(picture.GetPixels(), picture.RowBytes, default, extent, extent, content),
                   _ => Fault.Of(ImagingReason.Unsupported, picture.ColorType),
               }
               select OpenedImage.Of(FileMetadata.Empty with { Density = options.Dpi },
                   reading => IO.pure<PixelReader>(reading.Values ? frame.As(new PixelContent.Values()) : frame)) with { Pages = IO.pure(pages) };
    }

    internal static IO<OpenedImage> Camera(ImageBytes bytes, string name, IO<OpenedImage> elsewhere, bool orient = true) => HasImageIO ? AppleFiles.Image(bytes, name, orient: orient) : elsewhere;

    public static IO<Seq<FilePath>> Extract(FilePath source, FolderPath root) {
        return (from input in use(() => new FileStream(source.To(), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16, FileOptions.Asynchronous))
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

    internal static bool Unread(Error error) => Unidentified(error) || error.HasException<NotSupportedException>();

    internal static bool Thrown(Error error) => error.IsExceptional && !error.HasException<OperationCanceledException>();

    private static IO<T> Named<T>(ImageLocation file, IO<T> work)
        => work | @catch(Thrown, error => IO.fail<T>(Fault.Of(
                Unread(error) ? ImagingReason.UnknownFormat : ImagingReason.Unreadable, file.Name, inner: error)));

    private static IO<T> Entered<T>(ImageLocation file, Func<ImageBytes, ImageFamily, IO<T>> open)
        => from bytes in file.Data.Match(Some: static data => IO.pure<ImageBytes>(data),
               None: () => use(() => File.OpenHandle(file.Name, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)).Map<ImageBytes>(static opened => opened))
           from family in IO.lift(() => Family(bytes))
           from image in open(bytes, family)
           select image;

    private static ImageFamily Family(ImageBytes bytes) {
        Span<byte> header = stackalloc byte[s_tiff.HeaderSize];
        ReadOnlySpan<byte> held = header[..bytes.Fill(0, header)];
        return held.StartsWith("%PDF-"u8) ? ImageFamily.Pdf : ExrFile.IsExr(held) ? ImageFamily.Exr : s_tiff.TryDetectFormat(held, out _) ? ImageFamily.Tiff
            : held.StartsWith("#?"u8) ? ImageFamily.Radiance : ImageFamily.Raster;
    }

    // --- [WRITING]

    public IO<Unit> Write(FileMetadata metadata, Stream stream) {
        (ImageFormat format, OutputDepth depth, _) = Stored;
        return IO.lift(Fault.Unless(format.Depths.Exists(offered => offered == depth), ImagingReason.Unsupported, depth)
                .Bind(_ => Fault.Unless(Coded.ForAll(static quality => quality >= ImageFormat.Qualities.Low && quality <= ImageFormat.Qualities.High), ImagingReason.Range, Coded)))
            .Bind(_ => this switch {
                Raster { Target: { IsSome: true } target } raster => (raster with { Pixels = target.Fold(raster.Pixels, static (pixels, encoding) => pixels.Converted(encoding)), Target = None }).Write(metadata, stream),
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
