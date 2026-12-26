using System.Buffers;
using System.Drawing;
using System.Globalization;
using System.IO.Compression;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Skia.Editing.Quantities;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using SixLabors.ImageSharp.Advanced;
using SixLabors.ImageSharp.Formats;
using SixLabors.ImageSharp.Formats.Bmp;
using SixLabors.ImageSharp.Formats.Jpeg;
using SixLabors.ImageSharp.Formats.Png;
using SixLabors.ImageSharp.Formats.Png.Chunks;
using SixLabors.ImageSharp.Formats.Tga;
using SixLabors.ImageSharp.Formats.Tiff;
using SixLabors.ImageSharp.Metadata;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ImageFamily { Exr, Tiff, Raster }

public sealed record FileMetadata(Option<string> Software, Option<DateTimeOffset> Created, Option<double> Density, Map<string, string> Fields) {
    private const string StampForm = "yyyy:MM:dd HH:mm:ss";
    private const string ZoneForm = "zzz";
    private const string FieldBreak = ": ";
    private static readonly SearchValues<char> s_descriptionDelimiters = SearchValues.Create("\0\r\n\f\u0085\u2028\u2029");

    public static FileMetadata Empty { get; } = new(None, None, None, Map<string, string>());

    public Option<string> Stamp => Created.Map(static created => created.ToString(StampForm, CultureInfo.InvariantCulture));
    public Option<string> Zone => Created.Map(static created => string.Create(CultureInfo.InvariantCulture, $"{created:zzz}"));
    public Fin<Option<string>> Description
        => Fields.IsEmpty
            ? Option<string>.None
            : Fields.ToSeq().Find(static row => row.Key.Length is 0 || row.Key.Contains(FieldBreak, StringComparison.Ordinal)
                    || row.Key.AsSpan().ContainsAny(s_descriptionDelimiters) || row.Value.AsSpan().ContainsAny(s_descriptionDelimiters))
                .Match<Fin<Option<string>>>(
                    Some: static row => Fault.Of(ImagingReason.Malformed, row.Key),
                    None: () => Some(string.Join('\n', Fields.ToSeq().Map(static row => row.Key + FieldBreak + row.Value))));

    public static Option<DateTimeOffset> Stamped(string stamp, TimeSpan offset)
        => DateTime.TryParseExact(stamp, StampForm, CultureInfo.InvariantCulture, DateTimeStyles.None, out DateTime local)
            && offset.Ticks % TimeSpan.TicksPerMinute is 0 && offset.TotalHours is >= -14d and <= 14d
            && local.Ticks - offset.Ticks >= DateTime.MinValue.Ticks && local.Ticks - offset.Ticks <= DateTime.MaxValue.Ticks
                ? Some(new DateTimeOffset(local, offset))
                : None;

    public static Option<TimeSpan> Zoned(string zone)
        => DateTimeOffset.TryParseExact(zone, ZoneForm, CultureInfo.InvariantCulture, DateTimeStyles.None, out DateTimeOffset held) ? Some(held.Offset) : None;

    public static Seq<(string Key, string Value)> Fielded(string description)
        => toSeq(description.ReplaceLineEndings("\n").Split('\n', StringSplitOptions.RemoveEmptyEntries))
            .Choose(static line => line.Split(FieldBreak, 2) is [{ Length: > 0 } key, var value] ? Some((Key: key, Value: value)) : None);

    internal static Option<DateTimeOffset> Stamped(Option<string> stamp, Option<string> zone)
        => from local in stamp
           from offset in zone.Bind(Zoned)
           from created in Stamped(local, offset)
           select created;

    internal static Option<double> DotsPerInch(double resolution, int unit)
        => unit switch {
            (int)ResUnit.INCH => resolution,
            (int)ResUnit.CENTIMETER => resolution * 2.54d,
            _ => None,
        };
}

[SmartEnum<string>]
public sealed partial class JpegColor {
    public static readonly JpegColor Luminance = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Luminance)), JpegColorType.Luminance,
        static (encoding, created) => encoding.Gray(created).ToFin(RasterCodec.Untagged(encoding)).Map(Some));
    public static readonly JpegColor Ratio444 = new("ycbcr-444", JpegColorType.YCbCrRatio444, RasterCodec.Profiled);
    public static readonly JpegColor Ratio422 = new("ycbcr-422", JpegColorType.YCbCrRatio422, RasterCodec.Profiled);
    public static readonly JpegColor Ratio420 = new("ycbcr-420", JpegColorType.YCbCrRatio420, RasterCodec.Profiled);
    public static readonly JpegColor Ratio411 = new("ycbcr-411", JpegColorType.YCbCrRatio411, RasterCodec.Profiled);
    public static readonly JpegColor Ratio410 = new("ycbcr-410", JpegColorType.YCbCrRatio410, RasterCodec.Profiled);
    public static readonly JpegColor Rgb = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Rgb)), JpegColorType.Rgb, RasterCodec.Profiled);
    public static readonly JpegColor Cmyk = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Cmyk)), JpegColorType.Cmyk, RasterCodec.Implied);
    public static readonly JpegColor Ycck = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Ycck)), JpegColorType.Ycck, RasterCodec.Implied);

    internal JpegColorType Type { get; }

    [UseDelegateFromConstructor]
    internal partial Fin<Option<IccProfile>> Tag(ColorEncoding encoding, Option<DateTimeOffset> created);
}

public closed record RasterCodec {
    public sealed record Png(bool Wide) : RasterCodec {
        public static string Suffix { get; } = Extension(PngFormat.Instance);
        public static Seq<OutputDepth> Depths { get; } = [OutputDepth.UInt8, OutputDepth.UInt16];
    }

    public sealed record Jpeg : RasterCodec {
        public int Quality { get; }
        public JpegColor Color { get; }

        public static string Suffix { get; } = Extension(JpegFormat.Instance);
        public static Seq<OutputDepth> Depths { get; } = [OutputDepth.UInt8];
        public static Scale Qualities { get; } = Scale.Count.Within(1d, 100d);

        private Jpeg(int quality, JpegColor color) => (Quality, Color) = (quality, color);

        [MethodShape]
        public static Fin<Jpeg> Validated(int quality, JpegColor color)
            => Fault.Unless(quality >= Qualities.Low && quality <= Qualities.High, ImagingReason.Range, quality).Map(_ => new Jpeg(quality, color));
    }

    public sealed record Bmp : RasterCodec {
        public static string Suffix { get; } = Extension(BmpFormat.Instance);
        public static Seq<OutputDepth> Depths { get; } = [OutputDepth.UInt8];
    }

    public sealed record Targa(bool RunLength) : RasterCodec {
        public static string Suffix { get; } = Extension(TgaFormat.Instance);
        public static Seq<OutputDepth> Depths { get; } = [OutputDepth.UInt8];
        public static ColorEncoding Encoding => ColorEncoding.Srgb;
    }

    internal static Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> Implied { get; } =
        static (encoding, _) => encoding == Targa.Encoding ? Option<IccProfile>.None : Untagged(encoding);

    internal static string Extension(IImageFormat format) => $".{format.FileExtensions.First()}";

    internal static Fin<Option<IccProfile>> Profiled(ColorEncoding encoding, Option<DateTimeOffset> created) => encoding.Icc(created).ToFin(Untagged(encoding)).Map(Some);

    internal static Fault<ImagingReason> Untagged(ColorEncoding encoding) => Fault.Of(ImagingReason.Unsupported, encoding);
}

public closed record ImageFile {
    public sealed record Raster(PixelFrame Frame, bool Alpha, RasterCodec Codec) : ImageFile {
        private static readonly UTF8Encoding s_strictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

        public override IO<Unit> Write(FileMetadata metadata, Stream stream)
            => Codec switch {
                RasterCodec.Png png => Portable(png.Wide ? OutputDepth.UInt16 : OutputDepth.UInt8, metadata, stream),
                RasterCodec.Jpeg jpeg => Packed<Rgb24>(jpeg.Color.Tag, new JpegEncoder { Quality = jpeg.Quality, ColorType = jpeg.Color.Type }, metadata, stream),
                RasterCodec.Bmp => Packed(RasterCodec.Profiled, new BmpEncoder {
                    BitsPerPixel = Alpha ? BmpBitsPerPixel.Bit32 : BmpBitsPerPixel.Bit24, SupportTransparency = Alpha,
                }, metadata, stream),
                RasterCodec.Targa targa => Packed(RasterCodec.Implied, new TgaEncoder {
                    BitsPerPixel = Alpha ? TgaBitsPerPixel.Bit32 : TgaBitsPerPixel.Bit24, Compression = targa.RunLength ? TgaCompression.RunLength : TgaCompression.None,
                }, metadata, stream),
            }
            | @catch(static error => error.HasException<SixLabors.ImageSharp.ImageFormatException>(),
                error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, (Codec, Frame.Extent), inner: error)));

        private IO<Unit> Portable(OutputDepth depth, FileMetadata metadata, Stream stream)
            => (from tagged in IO.lift(Frame.Content.Encoding.Traverse(encoding => (Icc: encoding.Icc(metadata.Created), encoding.Cicp) switch {
                { Icc.IsNone: true, Cicp.IsNone: true } => Fault.Of(ImagingReason.Unsupported, encoding),
                var forms => Fin.Succ(forms),
            }).As())
                from valid in IO.lift(ValidatePngText(metadata.Fields))
                from image in use(static () => new SixLabors.ImageSharp.Image<Rgba64>(1, 1))
                from header in use(static () => new MemoryStream())
                from described in IO.lift(() => {
                    Described(image.Metadata, metadata, tagged.Bind(static forms => forms.Icc));
                    tagged.Bind(static forms => forms.Cicp).Iter(cicp => image.Metadata.CicpProfile = cicp);
                    image.Metadata.GetFormatMetadata(PngFormat.Instance).TextData = [.. metadata.Fields.ToSeq()
                        .Map(static field => new PngTextData(field.Key, field.Value, "", ""))];
                })
                let encoder = new PngEncoder { BitDepth = (PngBitDepth)depth.Bits, ColorType = Alpha ? PngColorType.RgbWithAlpha : PngColorType.Rgb }
                from encoded in IO.liftAsync(environment => image.SaveAsync(header, encoder, environment.Token).ToUnit())
                from written in PngBands.Written(header.GetBuffer().AsMemory(0, (int)header.Length), Frame, depth, Alpha ? 4 : 3, stream)
                select written).Bracket();

        private static Fin<Unit> ValidatePngText(Map<string, string> fields)
            => fields.ToSeq().Find(static field => field.Key.Length is < 1 or > 79
                    || field.Key[0] is ' ' || field.Key[^1] is ' ' || field.Key.Contains("  ", StringComparison.Ordinal)
                    || field.Key.AsSpan().ContainsAnyExceptInRange(' ', '\u00ff') || field.Key.AsSpan().ContainsAnyInRange('\u007f', '\u00a0')
                    || field.Value.AsSpan().Contains('\0') || (field.Value.AsSpan().ContainsAnyInRange('\ud800', '\udfff')
                        && Try.lift(() => s_strictUtf8.GetByteCount(field.Value)).Run().IsFail))
                .Match<Fin<Unit>>(Some: static field => Fault.Of(ImagingReason.Malformed, field.Key), None: static () => unit);

        private IO<Unit> Packed(Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> tag, IImageEncoder encoder, FileMetadata metadata, Stream stream)
            => Alpha ? Packed<Rgba32>(tag, encoder, metadata, stream) : Packed<Rgb24>(tag, encoder, metadata, stream);

        private IO<Unit> Packed<TPixel>(Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> tag, IImageEncoder encoder, FileMetadata metadata, Stream stream)
            where TPixel : unmanaged, IPixel<TPixel>
            => (from description in IO.lift(metadata.Description)
                from profile in IO.lift(Frame.Content.Encoding.Traverse(encoding => tag(encoding, metadata.Created)).As())
                from image in use(() => new SixLabors.ImageSharp.Image<TPixel>(Frame.Extent.Width, Frame.Extent.Height))
                from described in IO.lift(environment => {
                    Described(image.Metadata, metadata, profile.Flatten());
                    description.Iter(text => image.Metadata.ExifProfile?.SetValue(ExifTag.ImageDescription, text));
                    _ = Parallel.For(0, image.Height, new ParallelOptions { CancellationToken = environment.Token }, y => {
                        using SpanOwner<float> samples = SpanOwner<float>.Allocate(Unsafe.SizeOf<TPixel>() / OutputDepth.UInt8.SampleBytes * image.Width);
                        Frame.Samples(y, samples.Span);
                        OutputDepth.UInt8.Encode(samples.Span, MemoryMarshal.AsBytes(image.DangerousGetPixelRowMemory(y).Span));
                    });
                    return unit;
                })
                from saved in IO.liftAsync(environment => image.SaveAsync(stream, encoder, environment.Token).ToUnit())
                select saved).Bracket();

        private void Described(ImageMetadata image, FileMetadata metadata, Option<IccProfile> profile) {
            ExifProfile exif = new();
            metadata.Software.Iter(software => exif.SetValue(ExifTag.Software, software));
            metadata.Stamp.Iter(stamp => exif.SetValue(ExifTag.DateTimeOriginal, stamp));
            metadata.Zone.Iter(zone => exif.SetValue(ExifTag.OffsetTimeOriginal, zone));
            metadata.Density.Iter(density => {
                exif.SetValue(ExifTag.XResolution, new SixLabors.ImageSharp.Rational(density));
                exif.SetValue(ExifTag.YResolution, new SixLabors.ImageSharp.Rational(density));
                exif.SetValue(ExifTag.ResolutionUnit, (ushort)ResUnit.INCH);
                image.HorizontalResolution = density;
                image.VerticalResolution = density;
            });
            exif.SetValue(ExifTag.ColorSpace, Frame.Content.Encoding == Some(ColorEncoding.Srgb) ? (ushort)1 : ushort.MaxValue);
            image.ExifProfile = exif;
            profile.Iter(icc => image.IccProfile = icc);
        }
    }

    public sealed record Tiff(PixelFrame Frame, OutputDepth Depth, bool Alpha) : ImageFile {
        public static string Suffix { get; } = $".{TiffFormat.Instance.FileExtensions.MinBy(static suffix => suffix.Length)}";
        public static Seq<OutputDepth> Depths { get; } = toSeq(OutputDepth.Items).Strict();

        public override IO<Unit> Write(FileMetadata metadata, Stream stream) => TiffFiles.Written(this, metadata, stream);
    }

    public sealed record Dng(PixelFrame Frame, string CameraModel, Option<float> Exposure, Option<UnitsNet.Length> FocalLength, Option<float> Aperture) : ImageFile {
        public static Seq<OutputDepth> Depths { get; } = [OutputDepth.Float32];

        public static string Suffix => ".dng";

        public override IO<Unit> Write(FileMetadata metadata, Stream stream) => TiffFiles.Written(this, metadata, stream);
    }

    public sealed record Exr(Seq<ExrLayer<PixelFrame>> Layers, OutputDepth Depth, ExrCompression Codec, bool Multipart) : ImageFile {
        public new Seq<ExrLayer<PixelFrame>> Layers { get; init; } = Layers;

        public Map<string, string> Fields { get; init; }
        public Point DisplayOrigin { get; init; }

        public static Seq<OutputDepth> Depths { get; } = toSeq(OutputDepth.Items).Filter(static depth => depth.Levels.IsNone).Strict();

        public static string Suffix => ".exr";

        public static IO<T> Open<T>(string path, Func<ExrSource, IO<T>> read)
            => Opened(path, (stream, family) => family is ImageFamily.Exr ? ExrSource.Open(stream, read) : IO.fail<T>(Fault.Of(ImagingReason.UnknownFormat, path)));

        public override IO<Unit> Write(FileMetadata metadata, Stream stream) => ExrOutput.Write(this, metadata, stream);
    }

    public sealed record Document : ImageFile {
        public OutputDepth Depth { get; }
        public new Seq<DocumentLayer> Layers { get; }
        public PixelFrame Merged { get; }

        public static Seq<OutputDepth> Depths { get; } = toSeq(OutputDepth.Items).Filter(Documents.Keys.ContainsKey).Strict();

        internal Document(OutputDepth depth, Seq<DocumentLayer> layers, PixelFrame merged) => (Depth, Layers, Merged) = (depth, layers, merged);

        public static IO<Document> Read(string path) => Documents.Read(path);

        public static IO<Seq<DocumentLayerSource>> Sources(string path) => Documents.Sources(path);

        public static IO<Document> From(OutputDepth depth, Seq<DocumentLayer> layers, Func<PixelPass, PixelExtent, IO<PixelFrame>> render) => Documents.From(depth, layers, render);

        public override IO<Unit> Write(FileMetadata metadata, Stream stream) => Documents.Written(this, metadata, stream);
    }

    private static readonly TiffImageFormatDetector s_tiff = new();
    private static DecoderOptions Preserving { get; } = Decoding(ColorProfileHandling.Preserve);
    private static DecoderOptions Converting { get; } = Decoding(ColorProfileHandling.Convert);

    // --- [READING]

    public static FrozenSet<string> Extensions { get; } = Preserving.Configuration.ImageFormatsManager.ImageFormats
        .SelectMany(static format => format.FileExtensions).Select(static extension => $".{extension}")
        .Append(Exr.Suffix).Append(Dng.Suffix).ToFrozenSet(StringComparer.OrdinalIgnoreCase);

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

    public static IO<PixelFrame> Read(string path, Option<string> layer = default, bool values = false)
        => Opened(path, (stream, family) => family switch {
            ImageFamily.Exr => ExrSource.Open(stream, file => file.Read(layer)).Map(frame => values ? frame.As(new PixelContent.Values()) : frame),
            ImageFamily.Tiff => TiffFiles.Decoded(stream, path, values),
            ImageFamily.Raster => Decoded(stream, path, values: values),
        });

    public static IO<Seq<ExrPlane>> ExrPlanes(string path) => Exr.Open(path, static file => IO.pure(file.Planes));

    public static IO<PixelFrame> ReadPlane(string path, ExrPlane plane, Option<string> channel = default)
        => Exr.Open(path, file => file.Read(plane, channel));

    public static IO<Seq<string>> Layers(string path)
        => Opened(path, (stream, family) => family switch {
            ImageFamily.Exr => ExrSource.Open(stream, static file => IO.pure(file.Layers)),
            ImageFamily.Tiff => Documents.LayerNames(stream, path),
            ImageFamily.Raster => IO.liftAsync(environment => SixLabors.ImageSharp.Image.DetectFormatAsync(stream, environment.Token)).Map(static _ => Seq<string>()),
        });

    public static IO<FileMetadata> Metadata(string path)
        => Opened(path, (stream, family) => family switch {
            ImageFamily.Exr => ExrSource.Open(stream, static file => IO.pure(file.Metadata)),
            ImageFamily.Tiff => Described(stream)
                | @catch(Thrown, _ => TiffFiles.Described(stream, path)),
            ImageFamily.Raster => Described(stream),
        });

    internal static bool Thrown(Error error) => error.IsExceptional && !error.HasException<OperationCanceledException>();

    private static IO<FileStream> Reading(string path)
        => use(() => new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete, 1 << 16, FileOptions.Asynchronous));

    internal static IO<T> Opened<T>(string path, Func<FileStream, ImageFamily, IO<T>> read)
        => Reading(path).Bind(stream => IO.lift(() => {
                Span<byte> header = stackalloc byte[s_tiff.HeaderSize];
                int count = stream.ReadAtLeast(header, header.Length, throwOnEndOfStream: false);
                stream.Position = 0;
                return TinyEXR.ExrFile.IsExr(header[..count]) ? ImageFamily.Exr
                    : s_tiff.TryDetectFormat(header[..count], out _) ? ImageFamily.Tiff : ImageFamily.Raster;
            }).Bind(family => read(stream, family)))
            .Bracket()
            | @catch(Thrown, error => IO.fail<T>(Fault.Of(
                error.HasException<SixLabors.ImageSharp.UnknownImageFormatException>() || error.HasException<NotSupportedException>()
                    ? ImagingReason.UnknownFormat : ImagingReason.Unreadable, path, inner: error)));

    private static IO<FileMetadata> Described(Stream stream)
        => IO.liftAsync(environment => SixLabors.ImageSharp.Image.IdentifyAsync(Preserving, stream, environment.Token)).Map(static info => Stated(info.Metadata));

    private static FileMetadata Stated(ImageMetadata image)
        => new(
            Tagged(image, ExifTag.Software),
            FileMetadata.Stamped(Tagged(image, ExifTag.DateTimeOriginal), Tagged(image, ExifTag.OffsetTimeOriginal))
                | FileMetadata.Stamped(Tagged(image, ExifTag.DateTime), Tagged(image, ExifTag.OffsetTime)),
            Tagged(image, ExifTag.XResolution)
                .Bind(resolution => FileMetadata.DotsPerInch(resolution.ToDouble(), Tagged(image, ExifTag.ResolutionUnit).IfNone((ushort)ResUnit.INCH))),
            Map<string, string>().AddOrUpdateRange(
                toSeq(image.GetFormatMetadata(PngFormat.Instance).TextData).Map(static text => (Key: text.Keyword, text.Value))
                + Tagged(image, ExifTag.ImageDescription).ToSeq().Bind(FileMetadata.Fielded)));

    private static Option<T> Tagged<T>(ImageMetadata image, ExifTag<T> tag)
        => Optional(image.ExifProfile).Bind(exif => exif.TryGetValue(tag, out IExifValue<T>? found) && found.Value is { } held ? Some(held) : None);

    private static DecoderOptions Decoding(ColorProfileHandling handling) => new() { MaxFrames = 1, SegmentIntegrityHandling = SegmentIntegrityHandling.Strict, ColorProfileHandling = handling };

    internal static IO<PixelFrame> Decoded(Stream stream, string path, Option<AlphaConvention> declaredAlpha = default, bool values = false)
        => from rewound in IO.lift(() => stream.Seek(0, SeekOrigin.Begin))
           from info in IO.liftAsync(environment => SixLabors.ImageSharp.Image.IdentifyAsync(Preserving, stream, environment.Token))
           from chunked in !values && info.Metadata is { DecodedImageFormat: PngFormat, CicpProfile: null, IccProfile: null }
               ? IO.lift(() => PngBands.Encoding(stream)) : IO.pure(Option<ColorEncoding>.None)
           let alpha = declaredAlpha.IfNone(() => info.PixelType.AlphaRepresentation is PixelAlphaRepresentation.None
               && !info.PixelType.ColorType.HasFlag(PixelColorType.Indexed)
               && (info.Metadata.DecodedImageFormat is not PngFormat || info.Metadata.GetFormatMetadata(PngFormat.Instance).TransparentColor is null)
               ? AlphaConvention.Opaque : AlphaConvention.Straight)
           from stated in info.PixelType.ComponentInfo?.GetMaximumComponentPrecision() switch {
               1 or 2 or 4 or 8 => ReadSamples<Rgba32>(stream, values, chunked, alpha),
               16 => ReadSamples<Rgba64>(stream, values, chunked, alpha),
               _ => ReadSamples<RgbaVector>(stream, values, chunked, alpha),
           }
           from frame in stated.Match(Some: IO.pure, None: () => Converted(stream, path, alpha))
           select frame;

    internal static IO<PixelFrame> Converted(Stream stream, string path, AlphaConvention alpha)
        => Pixels<RgbaVector>(stream, Converting, _ => Some<PixelContent>(new PixelContent.Colors(alpha, Some(ColorEncoding.Srgb))))
            .Bind(converted => IO.lift(converted.ToFin(Fault.Of(ImagingReason.Unsupported, path))));

    private static IO<Option<PixelFrame>> ReadSamples<TPixel>(Stream stream, bool values, Option<ColorEncoding> chunked, AlphaConvention alpha) where TPixel : unmanaged, IPixel<TPixel>
        => Pixels<TPixel>(stream, Preserving, metadata => values ? Some<PixelContent>(new PixelContent.Values()) : EncodingOf(metadata, chunked).Map(held => held.Map<PixelContent>(encoding =>
            new PixelContent.Colors(alpha, Some(encoding)))));

    private static IO<Option<PixelFrame>> Pixels<TPixel>(Stream stream, DecoderOptions options, Func<ImageMetadata, Fin<Option<PixelContent>>> described)
        where TPixel : unmanaged, IPixel<TPixel>
        => (from rewound in IO.lift(() => stream.Seek(0, SeekOrigin.Begin))
            from image in use(IO.liftAsync(environment => SixLabors.ImageSharp.Image.LoadAsync<TPixel>(options, stream, environment.Token)))
            from content in IO.lift(described(image.Metadata))
            from frame in content.Traverse(held => Framed(image, held)).As()
            select frame).Bracket();

    private static Fin<Option<ColorEncoding>> EncodingOf(ImageMetadata metadata, Option<ColorEncoding> chunked)
        => (metadata.CicpProfile, metadata.IccProfile) switch {
            ( { } cicp, _) => ColorEncoding.Of(cicp).Map(Some),
            (null, { } icc) => ColorEncoding.Of(icc),
            (null, null) => Some(chunked.IfNone(ColorEncoding.Srgb)),
        };

    internal static IO<PixelFrame> Framed<TPixel>(SixLabors.ImageSharp.Image<TPixel> image, PixelContent content) where TPixel : unmanaged, IPixel<TPixel>
        => from oriented in IO.lift(() => image.Mutate(static context => context.AutoOrient()))
           from size in IO.lift(PixelExtent.Validated(image.Width, image.Height))
           let expansion = Optional(image.Metadata.CicpProfile).Filter(cicp => content is PixelContent.Colors && !cicp.FullRange)
               .Map(static _ => Expanding.Of(8 * Unsafe.SizeOf<TPixel>() / 4))
           from frame in PixelFrame.Filled(size, content, canvas => IO.lift(environment => ignore(Parallel.For(0, canvas.Height,
               new ParallelOptions { CancellationToken = environment.Token }, y => {
                   Span<Vector4> line = canvas.Span.GetRowSpan(y);
                   PixelOperations<TPixel>.Instance.ToVector4(image.Configuration, image.DangerousGetPixelRowMemory(y).Span, line);
                   expansion.Iter(kernel => canvas.Span.GetRowSpan(y).Into(canvas.Span.GetRowSpan(y), kernel));
               }))))
           select frame;

    private readonly struct Expanding(Vector4 gain, Vector4 offset) : IKernel<Vector4, Vector4> {
        public static Expanding Of(int bits) => new(new Vector4(new Vector3((float.ScaleB(1f, bits) - 1f) / (219f * float.ScaleB(1f, bits - 8))), 1f), new Vector4(new Vector3(-16f / 219f), 0f));

        public Vector4 Invoke(Vector4 source) => source * gain + offset;
    }

    // --- [WRITING]

    public abstract IO<Unit> Write(FileMetadata metadata, Stream stream);

    internal static IO<Unit> Sent(Stream stream, byte[] data) => IO.liftVAsync(environment => stream.WriteAsync(data, environment.Token).ToUnit());

    internal static Fin<(PixelFrame Frame, Option<ColorEncoding> Encoding)> Canvas(Seq<PixelFrame> frames)
        => from canvas in frames.Head.ToFin(Fault.Of(ImagingReason.NoSamples, frames.Count))
           from matched in frames.Map(static (frame, index) => (frame.Extent, Index: index))
               .Traverse(entry => Fault.Unless(entry.Extent == canvas.Extent, ImagingReason.Mismatch, entry.Extent, entry.Index)).As()
           from encoding in frames.Choose(static frame => frame.Content.Encoding).Distinct().Strict() switch {
               [] => Fin.Succ(Option<ColorEncoding>.None),
               [var one] => Some(one),
               var several => Fault.Of(ImagingReason.Mismatch, several),
           }
           select (canvas, encoding);
}
