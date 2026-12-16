using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.UI.Editing.Quantities;
using SixLabors.ImageSharp.Advanced;
using SixLabors.ImageSharp.Formats;
using SixLabors.ImageSharp.Formats.Bmp;
using SixLabors.ImageSharp.Formats.Jpeg;
using SixLabors.ImageSharp.Formats.Png;
using SixLabors.ImageSharp.Formats.Png.Chunks;
using SixLabors.ImageSharp.Formats.Tga;
using SixLabors.ImageSharp.Metadata;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FileMetadata(Option<string> Software, Option<DateTimeOffset> Created, Option<double> Density, Map<string, string> Fields) {
    private const string StampForm = "yyyy:MM:dd HH:mm:ss";
    private const string ZoneForm = "zzz";
    private const string FieldBreak = ": ";

    internal Option<string> Stamp => Created.Map(static created => created.ToString(StampForm, CultureInfo.InvariantCulture));
    internal Option<string> Zone => Created.Map(static created => created.ToString(ZoneForm, CultureInfo.InvariantCulture));
    internal Option<string> Description => Some(string.Join('\n', Fields.ToSeq().Map(static row => row.Key + FieldBreak + row.Value))).Filter(static text => text.Length > 0);

    internal static Option<DateTimeOffset> Stamped(string stamp, TimeSpan offset)
        => DateTime.TryParseExact(stamp, StampForm, CultureInfo.InvariantCulture, DateTimeStyles.None, out DateTime local)
            && offset.Ticks % TimeSpan.TicksPerMinute == 0 && offset.Duration() <= TimeSpan.FromHours(14)
                ? Some(new DateTimeOffset(local, offset))
                : None;

    internal static Option<TimeSpan> Zoned(string zone)
        => DateTimeOffset.TryParseExact(zone, ZoneForm, CultureInfo.InvariantCulture, DateTimeStyles.None, out DateTimeOffset held) ? Some(held.Offset) : None;

    internal static Seq<(string Key, string Value)> Fielded(string description)
        => toSeq(description.Split('\n')).Choose(static line => line.Split(FieldBreak, 2) is [var key, var value] ? Some((Key: key, Value: value)) : None);
}

[SmartEnum<string>]
public sealed partial class JpegColor {
    public static readonly JpegColor Luminance = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Luminance)), JpegColorType.Luminance, static (encoding, created) => encoding.Gray(created).ToFin(RasterCodec.Untagged(encoding)).Map(Some));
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
    public sealed record Png(bool Wide) : RasterCodec;

    public sealed record Jpeg : RasterCodec {
        private Jpeg(int quality, JpegColor color) => (Quality, Color) = (quality, color);

        public int Quality { get; }
        public JpegColor Color { get; }

        public static Scale Qualities { get; } = Scale.Count.Within(1d, 100d);

        [MethodShape]
        public static Fin<Jpeg> Validated(int quality, JpegColor color)
            => Fault.Unless(quality >= Qualities.Low && quality <= Qualities.High, ImagingReason.Range, quality).Map(_ => new Jpeg(quality, color));
    }

    public sealed record Bmp : RasterCodec;

    public sealed record Targa(bool RunLength) : RasterCodec;

    internal static Fin<Option<IccProfile>> Profiled(ColorEncoding encoding, Option<DateTimeOffset> created) => encoding.Icc(created).ToFin(Untagged(encoding)).Map(Some);

    internal static Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> Implied { get; } =
        static (encoding, _) => encoding == ColorEncoding.Srgb ? Option<IccProfile>.None : Untagged(encoding);

    internal static Fault<ImagingReason> Untagged(ColorEncoding encoding) => Fault.Of(ImagingReason.Unsupported, encoding);
}

public closed record ImageFile {

    // --- [CASES]

    public abstract IO<Unit> Write(FileMetadata metadata, Stream stream);

    public sealed record Raster(PixelFrame Frame, bool Alpha, RasterCodec Codec) : ImageFile {
        public override IO<Unit> Write(FileMetadata metadata, Stream stream)
            => Codec switch {
                RasterCodec.Png png => (png.Wide, Alpha) switch {
                    (false, false) => Portable<Rgb24>(OutputDepth.UInt8, PngBitDepth.Bit8, PngColorType.Rgb, metadata, stream),
                    (false, true) => Portable<Rgba32>(OutputDepth.UInt8, PngBitDepth.Bit8, PngColorType.RgbWithAlpha, metadata, stream),
                    (true, false) => Portable<Rgb48>(OutputDepth.UInt16, PngBitDepth.Bit16, PngColorType.Rgb, metadata, stream),
                    (true, true) => Portable<Rgba64>(OutputDepth.UInt16, PngBitDepth.Bit16, PngColorType.RgbWithAlpha, metadata, stream),
                },
                RasterCodec.Jpeg jpeg => Packed<Rgb24>(jpeg.Color.Tag, new JpegEncoder { Quality = jpeg.Quality, ColorType = jpeg.Color.Type }, metadata, stream),
                RasterCodec.Bmp => Alpha switch {
                    true => Packed<Rgba32>(RasterCodec.Profiled, new BmpEncoder { BitsPerPixel = BmpBitsPerPixel.Bit32, SupportTransparency = true }, metadata, stream),
                    false => Packed<Rgb24>(RasterCodec.Profiled, new BmpEncoder { BitsPerPixel = BmpBitsPerPixel.Bit24 }, metadata, stream),
                },
                RasterCodec.Targa { RunLength: var runLength } => (Alpha, runLength ? TgaCompression.RunLength : TgaCompression.None) switch {
                    (true, var compression) => Packed<Rgba32>(RasterCodec.Implied, new TgaEncoder { BitsPerPixel = TgaBitsPerPixel.Bit32, Compression = compression }, metadata, stream),
                    (false, var compression) => Packed<Rgb24>(RasterCodec.Implied, new TgaEncoder { BitsPerPixel = TgaBitsPerPixel.Bit24, Compression = compression }, metadata, stream),
                },
            }
            | @catch(static error => error.HasException<SixLabors.ImageSharp.ImageFormatException>(), error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, (Codec, Frame.Extent), inner: error)));

        private IO<Unit> Portable<TPixel>(OutputDepth depth, PngBitDepth bits, PngColorType color, FileMetadata metadata, Stream stream) where TPixel : unmanaged, IPixel<TPixel>
            => (from tagged in IO.lift(Frame.Content.Encoding.Traverse(encoding => (Icc: encoding.Icc(metadata.Created), encoding.Cicp) switch {
                    { Icc.IsNone: true, Cicp.IsNone: true } => Fault.Of(ImagingReason.Unsupported, encoding),
                var forms => Fin.Succ(forms),
            }).As())
                from image in use(() => new SixLabors.ImageSharp.Image<TPixel>(1, 1))
                from header in use(static () => new MemoryStream())
                from described in IO.lift(() => {
                    Described(image.Metadata, metadata, tagged.Bind(static forms => forms.Icc));
                    tagged.Bind(static forms => forms.Cicp).Iter(cicp => image.Metadata.CicpProfile = cicp);
                    image.Metadata.GetFormatMetadata(PngFormat.Instance).TextData = [.. metadata.Fields.ToSeq().Map(static field => new PngTextData(field.Key, field.Value, "", ""))];
                })
                from encoded in IO.liftAsync(environment => image.SaveAsync(header, new PngEncoder { BitDepth = bits, ColorType = color }, environment.Token).ToUnit())
                from written in PngBands.Written(header.GetBuffer().AsMemory(0, (int)header.Length), Frame, depth, Alpha ? 4 : 3, stream)
                select written).Bracket();

        private IO<Unit> Packed<TPixel>(Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> tag, IImageEncoder encoder, FileMetadata metadata, Stream stream)
            where TPixel : unmanaged, IPixel<TPixel>
            => (from profile in IO.lift(Frame.Content.Encoding.Traverse(encoding => tag(encoding, metadata.Created)).As())
                from image in use(() => new SixLabors.ImageSharp.Image<TPixel>(Frame.Extent.Width, Frame.Extent.Height))
                from described in IO.lift(() => {
                    Described(image.Metadata, metadata, profile.Flatten());
                    metadata.Description.Iter(text => image.Metadata.ExifProfile?.SetValue(ExifTag.ImageDescription, text));
                    _ = Parallel.For(0, image.Height, y => {
                        using SpanOwner<float> samples = SpanOwner<float>.Allocate(Unsafe.SizeOf<TPixel>() / OutputDepth.UInt8.SampleBytes * image.Width);
                        Frame.Samples(y, samples.Span);
                        OutputDepth.UInt8.Encode(samples.Span, MemoryMarshal.AsBytes(image.DangerousGetPixelRowMemory(y).Span));
                    });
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
        public override IO<Unit> Write(FileMetadata metadata, Stream stream) => TiffFiles.Written(this, metadata, stream);
    }

    public sealed record Dng(PixelFrame Frame, string CameraModel, Option<float> Exposure, Option<UnitsNet.Length> FocalLength, Option<float> Aperture) : ImageFile {
        public override IO<Unit> Write(FileMetadata metadata, Stream stream) => TiffFiles.Written(this, metadata, stream);
    }

    public sealed record Exr(Seq<ExrLayer<PixelFrame>> Layers, OutputDepth Depth, ExrCompression Codec, bool Multipart) : ImageFile {
        public static Seq<OutputDepth> Depths { get; } = toSeq(OutputDepth.Items).Filter(static depth => depth.Levels.IsNone).Strict();

        public override IO<Unit> Write(FileMetadata metadata, Stream stream) => OpenExr.Written(this, metadata, stream);
    }

    public sealed record Document : ImageFile {
        internal Document((OutputDepth Depth, uint Layers, uint Transparency) format, Seq<DocumentLayer> layers, PixelFrame merged)
            => (Format, Layers, Merged) = (format, layers, merged);

        internal (OutputDepth Depth, uint Layers, uint Transparency) Format { get; }
        internal Seq<DocumentLayer> Layers { get; }
        internal PixelFrame Merged { get; }

        public static Seq<OutputDepth> Depths { get; } = toSeq(OutputDepth.Items).Filter(Documents.Keys.ContainsKey).Strict();

        public static IO<Document> From(OutputDepth depth, Seq<DocumentLayer> layers, Func<PixelPass, PixelExtent, IO<PixelFrame>> render) => Documents.From(depth, layers, render);

        public override IO<Unit> Write(FileMetadata metadata, Stream stream) => Documents.Written(this, metadata, stream);
    }

    // --- [MATTES]

    public static Fin<PixelPass> Matte(PixelPass ids, Map<ushort, Vector3> colors)
        => PixelExtent.Validated(1 << 8, colors.Max.Map(static last => last.Key >> 8).IfNone(0) + 1).Map(PixelPass (size) => new PixelPass.Positional(ids, new PositionalOperation.Matte(
            PixelPass.Of(new PixelFrame(default, size, size, new PixelContent.Values(), block => Enumerable.Range(0, size.Width * size.Height)
                .Select(index => colors.Find((ushort)index).Map(static color => new Vector4(color, 1f)).IfNone(Vector4.Zero))
                .ToArray()
                .CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))))));

    // --- [READING]

    public static IO<PixelFrame> Read(string path, Option<string> layer = default) => Opened(path, (stream, named) => OpenExr.Loaded(stream, named, layer), Decoded);

    public static IO<FileMetadata> Metadata(string path) => Opened(path, static (stream, _) => OpenExr.Described(stream), Described);

    private static IO<T> Opened<T>(string path, Func<Stream, string, IO<T>> exr, Func<Stream, string, IO<T>> other)
        => use(() => new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, FileOptions.Asynchronous))
            .Bind(stream => iff(IO.lift(() => OpenExr.Claimed(stream)), exr(stream, path), other(stream, path)).As())
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<T>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    private static IO<FileMetadata> Described(Stream stream, string path)
        => IO.liftAsync(environment => SixLabors.ImageSharp.Image.IdentifyAsync(Preserving, stream, environment.Token))
            .Map(static info => Stated(info.Metadata))
            | @catch(
                static error => error.HasException<SixLabors.ImageSharp.UnknownImageFormatException>() || error.HasException<NotSupportedException>(),
                error => IO.fail<FileMetadata>(Fault.Of(ImagingReason.UnknownFormat, path, inner: error)));

    private static FileMetadata Stated(ImageMetadata image)
        => new(
            Tagged(image, ExifTag.Software),
            Dated(image, ExifTag.DateTimeOriginal, ExifTag.OffsetTimeOriginal) | Dated(image, ExifTag.DateTime, ExifTag.OffsetTime),
            from resolution in Tagged(image, ExifTag.XResolution)
            from inches in Tagged(image, ExifTag.ResolutionUnit).IfNone((ushort)ResUnit.INCH) switch {
                (ushort)ResUnit.INCH => Some(1d),
                (ushort)ResUnit.CENTIMETER => Some(2.54d),
                _ => Option<double>.None,
            }
            select resolution.ToDouble() * inches,
            Map<string, string>().AddOrUpdateRange(
                toSeq(image.GetFormatMetadata(PngFormat.Instance).TextData).Map(static text => (Key: text.Keyword, text.Value))
                + Tagged(image, ExifTag.ImageDescription).ToSeq().Bind(FileMetadata.Fielded)));

    private static Option<DateTimeOffset> Dated(ImageMetadata image, ExifTag<string> stamp, ExifTag<string> zone)
        => from local in Tagged(image, stamp)
           from offset in Tagged(image, zone).Bind(FileMetadata.Zoned)
           from created in FileMetadata.Stamped(local, offset)
           select created;

    private static Option<T> Tagged<T>(ImageMetadata image, ExifTag<T> tag)
        => Optional(image.ExifProfile).Bind(exif => exif.TryGetValue(tag, out IExifValue<T>? found) && found.Value is { } held ? Some(held) : None);

    private static DecoderOptions Preserving { get; } = Decoding(ColorProfileHandling.Preserve);
    private static DecoderOptions Converting { get; } = Decoding(ColorProfileHandling.Convert);

    private static DecoderOptions Decoding(ColorProfileHandling handling)
        => new() { MaxFrames = 1, SegmentIntegrityHandling = SegmentIntegrityHandling.Strict, ColorProfileHandling = handling };

    private static IO<PixelFrame> Decoded(Stream stream, string path)
        => (from info in IO.liftAsync(environment => SixLabors.ImageSharp.Image.IdentifyAsync(Preserving, stream, environment.Token))
            from chunked in IO.lift(() => PngBands.Encoding(stream))
            from stated in (toSeq(info.FrameMetadataCollection).Head.Exists(static frame =>
                    frame.ExifProfile is { } exif && exif.TryGetValue(ExifTag.SampleFormat, out IExifValue<ushort[]>? format) && format.Value is [(ushort)SampleFormat.IEEEFP, ..]),
                info.PixelType.ComponentInfo?.GetMaximumComponentPrecision()) switch {
                    (true, _) => TiffFiles.Floating(stream, path),
                    (_, <= 8) => Preserved<Rgba32>(stream, chunked),
                    (_, <= 16) => Preserved<Rgba64>(stream, chunked),
                    _ => Preserved<RgbaVector>(stream, chunked),
                }
            from frame in stated.Match(Some: IO.pure, None: () => Pixels<RgbaVector>(stream, Converting, static _ => Some(ColorEncoding.Srgb)).Bind(converted => IO.lift(converted.ToFin(Fault.Of(ImagingReason.Unsupported, path)))))
            select frame)
            | @catch(
                static error => error.HasException<SixLabors.ImageSharp.UnknownImageFormatException>() || error.HasException<NotSupportedException>(),
                error => IO.fail<PixelFrame>(Fault.Of(ImagingReason.UnknownFormat, path, inner: error)));

    private static IO<Option<PixelFrame>> Preserved<TPixel>(Stream stream, Option<ColorEncoding> chunked) where TPixel : unmanaged, IPixel<TPixel>
        => Pixels<TPixel>(stream, Preserving, metadata => (metadata.CicpProfile, metadata.IccProfile) switch {
            ( { } cicp, _) => ColorEncoding.Of(cicp).Map(Some),
            (null, { } icc) => ColorEncoding.Of(icc),
            (null, null) => Some(chunked.IfNone(ColorEncoding.Srgb)),
        });

    private static IO<Option<PixelFrame>> Pixels<TPixel>(Stream stream, DecoderOptions options, Func<ImageMetadata, Fin<Option<ColorEncoding>>> encoded) where TPixel : unmanaged, IPixel<TPixel>
        => (from rewound in IO.lift(() => stream.Seek(0, SeekOrigin.Begin))
            from image in use(IO.liftAsync(environment => SixLabors.ImageSharp.Image.LoadAsync<TPixel>(options, stream, environment.Token)))
            from encoding in IO.lift(encoded(image.Metadata))
            from frame in encoding.Traverse(held => Framed(image, new PixelContent.Colors(AlphaConvention.Straight, Some(held)))).As()
            select frame).Bracket();

    internal static IO<PixelFrame> Framed<TPixel>(SixLabors.ImageSharp.Image<TPixel> image, PixelContent content) where TPixel : unmanaged, IPixel<TPixel>
        => from oriented in IO.lift(() => image.Mutate(static context => context.AutoOrient()))
           from size in IO.lift(PixelExtent.Validated(image.Width, image.Height))
           let expansion = Optional(image.Metadata.CicpProfile).Filter(static cicp => !cicp.FullRange).Map(static _ => Expanding.Of(8 * Unsafe.SizeOf<TPixel>() / 4))
           from frame in PixelFrame.Filled(size, content, canvas => IO.lift(() => ignore(Parallel.For(0, canvas.Height, y => {
               Span<Vector4> line = canvas.Span.GetRowSpan(y);
               PixelOperations<TPixel>.Instance.ToVector4(image.Configuration, image.DangerousGetPixelRowMemory(y).Span, line);
               _ = expansion.Iter(kernel => canvas.Span.GetRowSpan(y).Into(canvas.Span.GetRowSpan(y), kernel));
           }))))
           select frame;

    private readonly struct Expanding(Vector4 gain, Vector4 offset) : IKernel<Vector4, Vector4> {
        public static Expanding Of(int bits)
            => new(new Vector4(new Vector3((float.ScaleB(1f, bits) - 1f) / (219f * float.ScaleB(1f, bits - 8))), 1f), new Vector4(new Vector3(-16f / 219f), 0f));

        public Vector4 Invoke(Vector4 source) => source * gain + offset;
    }

    // --- [WRITING]

    internal static Fin<(PixelFrame Frame, Option<ColorEncoding> Encoding)> Canvas(Seq<PixelFrame> frames, bool windowed)
        => from canvas in frames.Head.ToFin(Fault.Of(ImagingReason.NoSamples, frames.Count))
           from matched in frames.Map(static (frame, index) => (Frame: frame, Index: index))
               .Traverse(entry => Fault.Unless(entry.Frame.Extent == canvas.Extent && (!windowed || entry.Frame.Window == canvas.Window), ImagingReason.Mismatch, (entry.Frame.Window, entry.Frame.Extent), entry.Index))
               .As()
           from encoding in Encoded(frames)
           select (canvas, encoding);

    private static Fin<Option<ColorEncoding>> Encoded(Seq<PixelFrame> frames)
        => frames.Choose(static frame => frame.Content.Encoding).Distinct().Strict() switch {
            [] => Option<ColorEncoding>.None,
            [var one] => Some(one),
            var several => Fault.Of(ImagingReason.Mismatch, several),
        };
}
