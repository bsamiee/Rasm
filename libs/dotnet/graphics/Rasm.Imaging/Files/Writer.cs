using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using SixLabors.ImageSharp.Formats;
using SixLabors.ImageSharp.Formats.Jpeg;
using SixLabors.ImageSharp.Formats.Png;
using SixLabors.ImageSharp.Formats.Png.Chunks;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.PixelFormats;
using Wacton.Unicolour;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FileMetadata(string Software, DateTimeOffset Created, double Density, Map<string, string> Fields) {
    internal const string InteropId = "colorInteropID";
    internal const string InteropData = "data";

    internal string Stamp => Created.ToString("yyyy:MM:dd HH:mm:ss", CultureInfo.InvariantCulture);
}

[SmartEnum<string>]
public sealed partial class JpegColor {
    public static readonly JpegColor Luminance = new("luminance", JpegColorType.Luminance);
    public static readonly JpegColor Ratio444 = new("ycbcr-444", JpegColorType.YCbCrRatio444);
    public static readonly JpegColor Ratio422 = new("ycbcr-422", JpegColorType.YCbCrRatio422);
    public static readonly JpegColor Ratio420 = new("ycbcr-420", JpegColorType.YCbCrRatio420);
    public static readonly JpegColor Ratio411 = new("ycbcr-411", JpegColorType.YCbCrRatio411);
    public static readonly JpegColor Ratio410 = new("ycbcr-410", JpegColorType.YCbCrRatio410);
    public static readonly JpegColor Rgb = new("rgb", JpegColorType.Rgb);
    public static readonly JpegColor Cmyk = new("cmyk", JpegColorType.Cmyk);
    public static readonly JpegColor Ycck = new("ycck", JpegColorType.Ycck);

    internal JpegColorType Type { get; }
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RasterCodec {
    public sealed record Png(bool Wide) : RasterCodec;

    public sealed record Jpeg : RasterCodec {
        private Jpeg(int quality, JpegColor color) => (Quality, Color) = (quality, color);

        public int Quality { get; }
        public JpegColor Color { get; }

        public static Fin<Jpeg> Validated(int quality, JpegColor color) => Fault.Unless(quality is >= 1 and <= 100, ImagingReason.Range, quality).Map(_ => new Jpeg(quality, color));
    }
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ImageFile {
    public abstract IO<Unit> Write(FileMetadata metadata, Stream stream);

    public sealed record Raster(PixelFrame Frame, Option<ColorEncoding> Encoding, bool Alpha, RasterCodec Codec) : ImageFile {
        public override IO<Unit> Write(FileMetadata metadata, Stream stream) =>
            IO.liftAsync(async environment => {
                (IImageEncoder encoder, bool alpha, Option<ColorEncoding> profile) = Codec.Switch<Raster, (IImageEncoder, bool, Option<ColorEncoding>)>(
                    this,
                    png: static (file, png) => (
                        new PngEncoder { BitDepth = png.Wide ? PngBitDepth.Bit16 : PngBitDepth.Bit8, ColorType = file.Alpha ? PngColorType.RgbWithAlpha : PngColorType.Rgb },
                        file.Alpha,
                        file.Encoding),
                    jpeg: static (file, jpeg) => (
                        new JpegEncoder { Quality = jpeg.Quality, ColorType = jpeg.Color.Type },
                        false,
                        jpeg.Color.Type is JpegColorType.Luminance or JpegColorType.Cmyk or JpegColorType.Ycck ? Option<ColorEncoding>.None : file.Encoding));
                ExifProfile exif = new();
                exif.SetValue(ExifTag.Software, metadata.Software);
                exif.SetValue(ExifTag.DateTimeOriginal, metadata.Stamp);
                exif.SetValue(ExifTag.OffsetTimeOriginal, metadata.Created.ToString("zzz", CultureInfo.InvariantCulture));
                exif.SetValue(ExifTag.XResolution, new SixLabors.ImageSharp.Rational(metadata.Density));
                exif.SetValue(ExifTag.YResolution, new SixLabors.ImageSharp.Rational(metadata.Density));
                exif.SetValue(ExifTag.ResolutionUnit, (ushort)ResUnit.INCH);
                exif.SetValue(ExifTag.ColorSpace, Encoding.Exists(static held => held.Gamut == Gamut.StandardRgb && held.Transfer == Transfer.Gamma.Srgb) ? (ushort)1 : ushort.MaxValue);
                using SixLabors.ImageSharp.Image<RgbaVector> image = new(Frame.Extent.Width, Frame.Extent.Height);
                image.Metadata.HorizontalResolution = metadata.Density;
                image.Metadata.VerticalResolution = metadata.Density;
                image.Metadata.ExifProfile = exif;
                image.Metadata.IccProfile = profile.Bind(held => held.Icc(metadata.Created)).ValueUnsafe();
                image.Metadata.CicpProfile = profile.Bind(static held => held.Cicp).ValueUnsafe();
                image.Metadata.GetFormatMetadata(PngFormat.Instance).TextData = [.. metadata.Fields.ToSeq().Map(static field => new PngTextData(field.Key, field.Value, "", ""))];
                image.ProcessPixelRows(rows => {
                    for (int y = 0; y < rows.Height; y++)
                        CopyRow(Frame, alpha, y, MemoryMarshal.Cast<RgbaVector, Vector4>(rows.GetRowSpan(y)));
                });
                await image.SaveAsync(stream, encoder, environment.Token).ConfigureAwait(false);
                return unit;
            }).Catch(static error => error.HasException<SixLabors.ImageSharp.ImageFormatException>(), error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, (Codec, Frame.Extent), inner: error)));
    }

    public sealed record Tiff(PixelFrame Frame, OutputDepth Depth, Option<ColorEncoding> Encoding, bool Alpha) : ImageFile {
        public override IO<Unit> Write(FileMetadata metadata, Stream stream) =>
            Scanlines(stream, Frame, Depth, Alpha, metadata, Rgb(Depth, Encoding, metadata), []);
    }

    public sealed record Dng(PixelFrame Frame, Gamut Gamut, string CameraModel, Option<float> Exposure, Option<Length> FocalLength, Option<float> Aperture) : ImageFile {
        private const Photometric LinearRaw = (Photometric)34892;
        private const short D65 = 21;
        private static readonly float[] Neutral = [1f, 1f, 1f];
        private static readonly Seq<TiffFieldInfo> Optics = [
            new(TiffTag.EXIF_FNUMBER, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: true, passCount: false, "FNumber"),
            new(TiffTag.EXIF_FOCALLENGTH, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: true, passCount: false, "FocalLength"),
        ];

        public override IO<Unit> Write(FileMetadata metadata, Stream stream) =>
            from accepted in IO.lift(Fault.Unless(
                Exposure.ForAll(static stops => float.Abs(stops) < int.MaxValue) && FocalLength.ForAll(static focal => (double)focal.Millimeters is >= 0d and < int.MaxValue) && Aperture.ForAll(static stop => stop is >= 0f and < int.MaxValue),
                ImagingReason.Range, (Exposure, FocalLength, Aperture)))
            let native = Gamut.Columns(Gamut.Configuration, ColourSpace.Xyz, Gamut.Configuration, ColourSpace.RgbLinear)
            from written in Scanlines(stream, Frame, OutputDepth.Float32, alpha: false, metadata, [
                (TiffTag.SUBFILETYPE, [0]),
                (TiffTag.PHOTOMETRIC, [LinearRaw]),
                (TiffTag.COMPRESSION, [Compression.NONE]),
                (TiffTag.UNIQUECAMERAMODEL, [CameraModel]),
                (TiffTag.DNGVERSION, [new byte[] { 1, 4, 0, 0 }]),
                (TiffTag.DNGBACKWARDVERSION, [new byte[] { 1, 4, 0, 0 }]),
                (TiffTag.COLORMATRIX1, [9, new[] { native.M11, native.M21, native.M31, native.M12, native.M22, native.M32, native.M13, native.M23, native.M33 }]),
                (TiffTag.CALIBRATIONILLUMINANT1, [D65]),
                (TiffTag.ASSHOTNEUTRAL, [3, Neutral]),
                .. Exposure.Map(static stops => (TiffTag.BASELINEEXPOSURE, new object[] { stops })).ToSeq(),
                .. FocalLength.Map(static focal => (TiffTag.EXIF_FOCALLENGTH, new object[] { (float)focal.Millimeters })).ToSeq(),
                .. Aperture.Map(static stop => (TiffTag.EXIF_FNUMBER, new object[] { stop })).ToSeq(),
            ], Optics)
            select written;
    }

    private static Fin<PixelFrame> Canvas(Seq<PixelFrame> frames, bool windowed) =>
        from canvas in frames.Head.ToFin(Fault.Of(ImagingReason.Empty, frames.Count))
        from matched in frames.Map(static (frame, index) => (Frame: frame, Index: index))
            .Traverse(entry => Fault.Unless(entry.Frame.Extent == canvas.Extent && (!windowed || entry.Frame.Window == canvas.Window), ImagingReason.Mismatch, (entry.Frame.Window, entry.Frame.Extent), entry.Index))
            .As()
        select canvas;

    private static void CopyRow(PixelFrame frame, bool alpha, int y, Span<Vector4> line) {
        Rectangle visible = Rectangle.Intersect(frame.Window, new Rectangle(0, 0, frame.Extent.Width, frame.Extent.Height));
        line.Clear();
        if (y < visible.Top || y >= visible.Bottom)
            return;
        ReadOnlySpan<Vector4> source = frame.View.Span.GetRowSpan(y - frame.Origin.Y).Slice(visible.Left - frame.Origin.X, visible.Width);
        if (alpha)
            source.CopyTo(line[visible.Left..visible.Right]);
        else
            Associated(source, line[visible.Left..visible.Right]);
    }

    private static Seq<(TiffTag Tag, object[] Values)> Rgb(OutputDepth depth, Option<ColorEncoding> encoding, FileMetadata metadata) => [
        (TiffTag.PHOTOMETRIC, [Photometric.RGB]),
        (TiffTag.COMPRESSION, [Compression.ADOBE_DEFLATE]),
        (TiffTag.PREDICTOR, [depth.Levels.IsNone ? Predictor.FLOATINGPOINT : depth.Bits == 8 * depth.SampleBytes ? Predictor.HORIZONTAL : Predictor.NONE]),
        .. encoding.Bind(held => held.Icc(metadata.Created)).Map(static profile => profile.ToByteArray()).Map(static bytes => (TiffTag.ICCPROFILE, new object[] { bytes.Length, bytes })).ToSeq(),
    ];

    private static IO<Unit> Scanlines(Stream stream, PixelFrame frame, OutputDepth depth, bool alpha, FileMetadata metadata, Seq<(TiffTag Tag, object[] Values)> fields, Seq<TiffFieldInfo> custom) {
        Seq<(TiffTag Tag, object[] Values)> directory = [
            (TiffTag.IMAGEWIDTH, [frame.Extent.Width]),
            (TiffTag.IMAGELENGTH, [frame.Extent.Height]),
            (TiffTag.BITSPERSAMPLE, [depth.Bits]),
            (TiffTag.SAMPLESPERPIXEL, [alpha ? 4 : 3]),
            (TiffTag.SAMPLEFORMAT, [depth.Levels.IsSome ? SampleFormat.UINT : SampleFormat.IEEEFP]),
            (TiffTag.PLANARCONFIG, [PlanarConfig.CONTIG]),
            (TiffTag.ORIENTATION, [Orientation.TOPLEFT]),
            .. alpha ? Seq((TiffTag.EXTRASAMPLES, new object[] { 1, new[] { (short)ExtraSample.UNASSALPHA } })) : [],
            (TiffTag.SOFTWARE, [metadata.Software]),
            (TiffTag.DATETIME, [metadata.Stamp]),
            (TiffTag.XRESOLUTION, [(float)metadata.Density]),
            (TiffTag.YRESOLUTION, [(float)metadata.Density]),
            (TiffTag.RESOLUTIONUNIT, [ResUnit.INCH]),
            .. fields,
        ];
        return (from tiff in use(IO.lift(() => Optional(BitMiracle.LibTiff.Classic.Tiff.ClientOpen(nameof(Tiff), "w", stream, new BorrowedTiffStream())).ToFin(Fault.Of(ImagingReason.Refused, frame.Extent))))
                from merged in IO.lift(() => tiff.MergeFieldInfo([.. custom], custom.Count))
                from described in IO.lift(directory.TraverseM(field => Fault.Unless(tiff.SetField(field.Tag, field.Values), ImagingReason.Refused, field.Tag)).As())
                from stripped in IO.lift(Fault.Unless(tiff.SetField(TiffTag.ROWSPERSTRIP, tiff.DefaultStripSize(0)), ImagingReason.Refused, TiffTag.ROWSPERSTRIP))
                from sized in IO.lift(Fault.Unless(tiff.ScanlineSize() > 0, ImagingReason.Oversize, (frame.Extent, depth, alpha)))
                from written in IO.lift(Fin<Unit> (environment) => {
                    int channels = alpha ? 4 : 3;
                    using MemoryOwner<byte> line = MemoryOwner<byte>.Allocate(tiff.ScanlineSize());
                    using SpanOwner<Vector4> pixels = SpanOwner<Vector4>.Allocate(frame.Extent.Width);
                    using SpanOwner<float> samples = SpanOwner<float>.Allocate(channels * frame.Extent.Width);
                    ArraySegment<byte> segment = line.DangerousGetArray();
                    for (int y = 0; y < frame.Extent.Height; y++) {
                        if (environment.Token.IsCancellationRequested)
                            return Errors.Cancelled;
                        CopyRow(frame, alpha, y, pixels.Span);
                        MemoryMarshal.Cast<Vector4, float>(pixels.Span).AsSpan2D(frame.Extent.Width, 4)[.., ..channels].CopyTo(samples.Span.AsSpan2D(frame.Extent.Width, channels));
                        depth.Encode(samples.Span, line.Span);
                        if (!tiff.WriteScanline(segment.Array, segment.Offset, y, 0))
                            return Fault.Of(ImagingReason.Refused, frame.Extent, y);
                    }
                    return Fault.Unless(tiff.Flush(), ImagingReason.Refused, frame.Extent);
                })
                select written).Bracket();
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class BorrowedTiffStream : TiffStream {
    public override void Close(object clientData) { }
}
