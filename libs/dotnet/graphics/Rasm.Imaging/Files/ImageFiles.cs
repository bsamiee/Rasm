using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp.Advanced;
using SixLabors.ImageSharp.ColorProfiles;
using SixLabors.ImageSharp.Formats;
using SixLabors.ImageSharp.Formats.Jpeg;
using SixLabors.ImageSharp.Formats.Png;
using SixLabors.ImageSharp.Formats.Png.Chunks;
using SixLabors.ImageSharp.Metadata;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;
using static Wacton.Unicolour.RgbModels;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FileMetadata(string Software, DateTimeOffset Created, double Density, Map<string, string> Fields) {
    internal string Stamp => Created.ToString("yyyy:MM:dd HH:mm:ss", CultureInfo.InvariantCulture);
}

[SmartEnum<string>]
public sealed partial class JpegColor {
    public static readonly JpegColor Luminance = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Luminance)), JpegColorType.Luminance, profiled: false);
    public static readonly JpegColor Ratio444 = new("ycbcr-444", JpegColorType.YCbCrRatio444, profiled: true);
    public static readonly JpegColor Ratio422 = new("ycbcr-422", JpegColorType.YCbCrRatio422, profiled: true);
    public static readonly JpegColor Ratio420 = new("ycbcr-420", JpegColorType.YCbCrRatio420, profiled: true);
    public static readonly JpegColor Ratio411 = new("ycbcr-411", JpegColorType.YCbCrRatio411, profiled: true);
    public static readonly JpegColor Ratio410 = new("ycbcr-410", JpegColorType.YCbCrRatio410, profiled: true);
    public static readonly JpegColor Rgb = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Rgb)), JpegColorType.Rgb, profiled: true);
    public static readonly JpegColor Cmyk = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Cmyk)), JpegColorType.Cmyk, profiled: false);
    public static readonly JpegColor Ycck = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Ycck)), JpegColorType.Ycck, profiled: false);

    internal JpegColorType Type { get; }
    internal bool Profiled { get; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RasterCodec {
    public sealed record Png(bool Wide) : RasterCodec;

    public sealed record Jpeg : RasterCodec {
        private Jpeg(int quality, JpegColor color) => (Quality, Color) = (quality, color);

        public int Quality { get; }
        public JpegColor Color { get; }

        public static Fin<Jpeg> Validated(int quality, JpegColor color) => Fault.Unless(quality is >= 1 and <= 100, ImagingReason.Range, quality).Map(_ => new Jpeg(quality, color));
    }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ImageFile {

    // --- [CASES]

    public abstract IO<Unit> Write(FileMetadata metadata, Stream stream);

    public sealed record Raster(PixelFrame Frame, Option<ColorEncoding> Encoding, bool Alpha, RasterCodec Codec) : ImageFile {
        public override IO<Unit> Write(FileMetadata metadata, Stream stream)
            => Codec.Switch(
                (File: this, Metadata: metadata, Stream: stream),
                png: static (state, png) => (png.Wide, state.File.Alpha) switch {
                    (false, false) => state.File.Saved<Associated, Rgb24>(new PngEncoder { BitDepth = PngBitDepth.Bit8, ColorType = PngColorType.Rgb }, state.File.Encoding, state.Metadata, state.Stream),
                    (false, true) => state.File.Saved<Straight, Rgba32>(new PngEncoder { BitDepth = PngBitDepth.Bit8, ColorType = PngColorType.RgbWithAlpha }, state.File.Encoding, state.Metadata, state.Stream),
                    (true, false) => state.File.Saved<Associated, Rgb48>(new PngEncoder { BitDepth = PngBitDepth.Bit16, ColorType = PngColorType.Rgb }, state.File.Encoding, state.Metadata, state.Stream),
                    (true, true) => state.File.Saved<Straight, Rgba64>(new PngEncoder { BitDepth = PngBitDepth.Bit16, ColorType = PngColorType.RgbWithAlpha }, state.File.Encoding, state.Metadata, state.Stream),
                },
                jpeg: static (state, jpeg) => state.File.Saved<Associated, Rgb24>(
                    new JpegEncoder { Quality = jpeg.Quality, ColorType = jpeg.Color.Type }, state.File.Encoding.Filter(_ => jpeg.Color.Profiled), state.Metadata, state.Stream))
            | @catch(static error => error.HasException<SixLabors.ImageSharp.ImageFormatException>(), error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, (Codec, Frame.Extent), inner: error)));

        private IO<Unit> Saved<TAlpha, TPixel>(IImageEncoder encoder, Option<ColorEncoding> profile, FileMetadata metadata, Stream stream)
            where TAlpha : struct, IKernel<Vector4, Vector4> where TPixel : unmanaged, IPixel<TPixel>
            => (from image in use(() => new SixLabors.ImageSharp.Image<TPixel>(Frame.Extent.Width, Frame.Extent.Height))
                from described in IO.lift(() => {
                    ExifProfile exif = new();
                    exif.SetValue(ExifTag.Software, metadata.Software);
                    exif.SetValue(ExifTag.DateTimeOriginal, metadata.Stamp);
                    exif.SetValue(ExifTag.OffsetTimeOriginal, metadata.Created.ToString("zzz", CultureInfo.InvariantCulture));
                    exif.SetValue(ExifTag.XResolution, new SixLabors.ImageSharp.Rational(metadata.Density));
                    exif.SetValue(ExifTag.YResolution, new SixLabors.ImageSharp.Rational(metadata.Density));
                    exif.SetValue(ExifTag.ResolutionUnit, (ushort)ResUnit.INCH);
                    exif.SetValue(ExifTag.ColorSpace, Encoding == Some(ReadEncoding) ? (ushort)1 : ushort.MaxValue);
                    image.Metadata.HorizontalResolution = metadata.Density;
                    image.Metadata.VerticalResolution = metadata.Density;
                    image.Metadata.ExifProfile = exif;
                    profile.Bind(held => held.Icc(metadata.Created)).Iter(icc => image.Metadata.IccProfile = icc);
                    profile.Bind(static held => held.Cicp).Iter(cicp => image.Metadata.CicpProfile = cicp);
                    image.Metadata.GetFormatMetadata(PngFormat.Instance).TextData = [.. metadata.Fields.ToSeq().Map(static field => new PngTextData(field.Key, field.Value, "", ""))];
                    ParallelHelper.For(0, image.Height, new Rows<TAlpha, TPixel>(Frame, image));
                })
                from saved in IO.liftAsync(environment => image.SaveAsync(stream, encoder, environment.Token).ToUnit())
                select saved).Bracket();

        private readonly struct Rows<TAlpha, TPixel>(PixelFrame frame, SixLabors.ImageSharp.Image<TPixel> image) : IAction
            where TAlpha : struct, IKernel<Vector4, Vector4> where TPixel : unmanaged, IPixel<TPixel> {
            public void Invoke(int i) => frame.Scanline(i, image.DangerousGetPixelRowMemory(i).Span, default(Stored<TAlpha, TPixel>));
        }

        private readonly struct Stored<TAlpha, TPixel> : IKernel<Vector4, TPixel> where TAlpha : struct, IKernel<Vector4, Vector4> where TPixel : unmanaged, IPixel<TPixel> {
            public TPixel Invoke(Vector4 source) => TPixel.FromVector4(default(TAlpha).Invoke(source));
        }
    }

    // --- [READING]

    public static ColorEncoding ReadEncoding { get; } = new(Gamut.StandardRgb, Transfer.Gamma.Srgb);

    public static IO<PixelFrame> Read(string path, Option<string> layer = default)
        => use(() => new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, FileOptions.Asynchronous))
            .Bind(stream => iff(IO.lift(() => Claimed(stream)), Loaded(stream, path, layer), Decoded(stream, path)).As())
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<PixelFrame>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    // --- [RASTER]

    private static DecoderOptions Decoding { get; } = new() { MaxFrames = 1, SegmentIntegrityHandling = SegmentIntegrityHandling.Strict, ColorProfileHandling = ColorProfileHandling.Preserve };

    private static IO<PixelFrame> Decoded(Stream stream, string path)
        => (from info in IO.liftAsync(environment => SixLabors.ImageSharp.Image.IdentifyAsync(Decoding, stream, environment.Token))
            from rewound in IO.lift(() => stream.Seek(0, SeekOrigin.Begin))
            from image in iff(
                toSeq(info.FrameMetadataCollection).Head.Exists(static frame =>
                    frame.ExifProfile is { } exif && exif.TryGetValue(ExifTag.SampleFormat, out IExifValue<ushort[]>? format) && format.Value is [(ushort)SampleFormat.IEEEFP, ..]),
                Floating(stream, path),
                use(IO.liftAsync(environment => SixLabors.ImageSharp.Image.LoadAsync<RgbaVector>(Decoding, stream, environment.Token)))).As()
            from converted in IO.lift(Conversion(image.Metadata, path))
            from oriented in IO.lift(() => image.Mutate(static context => context.AutoOrient()))
            from size in IO.lift(PixelExtent.Validated(image.Width, image.Height))
            from frame in IO.lift(() => new PixelFrame(Point.Empty, size, size, block => {
                image.CopyPixelDataTo(MemoryMarshal.Cast<float, RgbaVector>(block));
                converted(MemoryMarshal.Cast<float, Vector4>(block));
            }))
            select frame)
            .Bracket()
            | @catch(
                static error => error.HasException<SixLabors.ImageSharp.UnknownImageFormatException>() || error.HasException<NotSupportedException>(),
                error => IO.fail<PixelFrame>(Fault.Of(ImagingReason.UnknownFormat, path, inner: error)));

    // --- [COLOR]

    private static readonly Action<Span<Vector4>> s_kept = static _ => { };
    private static readonly Fin<IccProfile> s_readProfile = ReadEncoding.Icc().ToFin(Fault.Of(ImagingReason.Unsupported, ReadEncoding.Transfer));
    private static readonly Lazy<float[]> s_perceptual = new(static () => Codes(static code => Rec2100Pq.ToLinear(code, Transfer.Pq.High.Range)));
    private static readonly Lazy<float[]> s_hybrid = new(static () => Codes(static code => Rec2100Hlg.ToLinear(code, Transfer.Hlg.High.Range) / Rec2100Hlg.ToLinear(1d, Transfer.Hlg.High.Range)));

    private static float[] Codes(Func<double, double> linear) => [.. Enumerable.Range(0, ushort.MaxValue + 1).Select(code => (float)linear(code / (double)ushort.MaxValue))];

    private static Fin<Action<Span<Vector4>>> Conversion(ImageMetadata metadata, string path)
        => (metadata.CicpProfile, metadata.IccProfile) switch {
            ( { } cicp, _) => ColorEncoding.Of(cicp).Bind(encoding => encoding switch {
                { Transfer: Transfer.Pq { Range: var range } } => Displayed(encoding.Gamut, range.WhiteLuminance, 0f, s_perceptual.Value),
                { Transfer: Transfer.Hlg { Range: var range } } => Displayed(
                    encoding.Gamut, range.MaxLuminance, 0.2f + (0.42f * float.Log10((float)(range.MaxLuminance / Wacton.Unicolour.DynamicRange.High.MaxLuminance))), s_hybrid.Value),
                _ when encoding == ReadEncoding => s_kept,
                _ => encoding.Icc().ToFin(Fault.Of(ImagingReason.Unsupported, (path, encoding.Transfer))).Bind(Profiled),
            }),
            (null, { } profile) => Profiled(profile),
            (null, null) => s_kept,
        };

    private static Action<Span<Vector4>> Displayed(Gamut gamut, double white, float systemExponent, float[] codes)
        => new DisplayLight(codes, gamut.Luminance, systemExponent, gamut.MatrixTo(ReadEncoding.Gamut) * Matrix4x4.CreateScale((float)(white / ReadEncoding.Transfer.Range.WhiteLuminance))) switch {
            var light => pixels => pixels.Into(pixels, light),
        };

    private static Fin<Action<Span<Vector4>>> Profiled(IccProfile profile)
        => s_readProfile.Map(target => new ColorProfileConverter(new ColorConversionOptions { SourceIccProfile = profile, TargetIccProfile = target }))
            .Map(static Action<Span<Vector4>> (converter) => pixels => Profiled(pixels, converter));

    private static unsafe void Profiled(Span<Vector4> pixels, ColorProfileConverter converter) {
        int bands = int.Min(Environment.ProcessorCount, 1 + (pixels.Length / (1 << 14)));
        fixed (Vector4* at = pixels)
            ParallelHelper.For(0, bands, new ProfiledBand(at, pixels.Length, bands, converter));
    }

    private readonly unsafe struct ProfiledBand(Vector4* pixels, int length, int bands, ColorProfileConverter converter) : IAction {
        public void Invoke(int i) {
            int first = (int)((long)length * i / bands);
            Span<Vector4> band = new(pixels + first, (int)((long)length * (i + 1) / bands) - first);
            using SpanOwner<Rgb> colors = SpanOwner<Rgb>.Allocate(band.Length);
            Rgb.FromScaledVector4(band, colors.Span);
            converter.Convert(colors.Span, colors.Span);
            fixed (Rgb* converted = colors.Span)
                ParallelHelper.For(0, band.Length, new Recolored(converted, pixels + first), int.MaxValue);
        }
    }

    private readonly unsafe struct Recolored(Rgb* colors, Vector4* pixels) : IAction {
        public void Invoke(int i) => pixels[i] = new(colors[i].ToScaledVector3(), pixels[i].W);
    }

    private readonly struct DisplayLight(float[] codes, Vector3 luminance, float systemExponent, Matrix4x4 display) : IKernel<Vector4, Vector4> {
        private static readonly Vector3 s_offset = new(Transfer.Gamma.Srgb.Offset);
        private static readonly Vector3 s_power = new(1f / Transfer.Gamma.Srgb.Exponent);
        private static readonly (Vector3 Knee, Vector3 Slope) s_joint = ExponentStyle.Joint(new(Transfer.Gamma.Srgb.Exponent), s_offset);

        public Vector4 Invoke(Vector4 source) {
            Vector3 scene = new(Linear(source.X), Linear(source.Y), Linear(source.Z));
            return new(Coded(Vector3.Transform(scene * float.Pow(Vector3.Dot(scene, luminance), systemExponent), display)), source.W);
        }

        private float Linear(float code) => codes[(int)float.Round(float.Clamp(code, 0f, 1f) * ushort.MaxValue, MidpointRounding.ToEven)];

        private static Vector3 Coded(Vector3 linear) {
            Vector3 magnitude = Vector3.Abs(linear);
            return Vector3.CopySign(
                Vector3.ConditionalSelect(
                    Vector3.GreaterThan(magnitude, s_joint.Knee * s_joint.Slope),
                    ((Vector3.One + s_offset) * Vector3.Exp(Vector3.Log(magnitude) * s_power)) - s_offset,
                    magnitude / s_joint.Slope),
                linear);
        }
    }

    // --- [WRITING]

    private static Fin<PixelFrame> Canvas(Seq<PixelFrame> frames, bool windowed)
        => from canvas in frames.Head.ToFin(Fault.Of(ImagingReason.NoSamples, frames.Count))
           from matched in frames.Map(static (frame, index) => (Frame: frame, Index: index))
               .Traverse(entry => Fault.Unless(entry.Frame.Extent == canvas.Extent && (!windowed || entry.Frame.Window == canvas.Window), ImagingReason.Mismatch, (entry.Frame.Window, entry.Frame.Extent), entry.Index))
               .As()
           select canvas;

    public static void Unassociated(Span<Vector4> pixels) => pixels.Into(pixels, default(Unassociated));
}
