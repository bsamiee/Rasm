using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text.Json;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using SixLabors.ImageSharp.Advanced;
using SixLabors.ImageSharp.ColorProfiles;
using SixLabors.ImageSharp.Formats;
using SixLabors.ImageSharp.Formats.Jpeg;
using SixLabors.ImageSharp.Formats.Png;
using SixLabors.ImageSharp.Formats.Png.Chunks;
using SixLabors.ImageSharp.Formats.Tiff.Constants;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;
using UnitsNet;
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
            => (from image in use(() => new SixLabors.ImageSharp.Image<RgbaVector>(Frame.Extent.Width, Frame.Extent.Height))
                let coded = Codec.Switch<Raster, (IImageEncoder Encoder, bool Alpha, Option<ColorEncoding> Profile)>(
                    this,
                    png: static (file, png) => (
                        new PngEncoder { BitDepth = png.Wide ? PngBitDepth.Bit16 : PngBitDepth.Bit8, ColorType = file.Alpha ? PngColorType.RgbWithAlpha : PngColorType.Rgb },
                        file.Alpha,
                        file.Encoding),
                    jpeg: static (file, jpeg) => (new JpegEncoder { Quality = jpeg.Quality, ColorType = jpeg.Color.Type }, false, file.Encoding.Filter(_ => jpeg.Color.Profiled)))
                from described in IO.lift(() => {
                    ExifProfile exif = new();
                    exif.SetValue(ExifTag.Software, metadata.Software);
                    exif.SetValue(ExifTag.DateTimeOriginal, metadata.Stamp);
                    exif.SetValue(ExifTag.OffsetTimeOriginal, metadata.Created.ToString("zzz", CultureInfo.InvariantCulture));
                    Seq(ExifTag.XResolution, ExifTag.YResolution).Iter(tag => exif.SetValue(tag, new SixLabors.ImageSharp.Rational(metadata.Density)));
                    exif.SetValue(ExifTag.ResolutionUnit, (ushort)ResUnit.INCH);
                    exif.SetValue(ExifTag.ColorSpace, Encoding.Exists(static held => held.Gamut == Gamut.StandardRgb && held.Transfer == Transfer.Gamma.Srgb) ? (ushort)1 : ushort.MaxValue);
                    image.Metadata.HorizontalResolution = metadata.Density;
                    image.Metadata.VerticalResolution = metadata.Density;
                    image.Metadata.ExifProfile = exif;
                    coded.Profile.Bind(held => held.Icc(metadata.Created)).Iter(icc => image.Metadata.IccProfile = icc);
                    coded.Profile.Bind(static held => held.Cicp).Iter(cicp => image.Metadata.CicpProfile = cicp);
                    image.Metadata.GetFormatMetadata(PngFormat.Instance).TextData = [.. metadata.Fields.ToSeq().Map(static field => new PngTextData(field.Key, field.Value, "", ""))];
                    Range(0, image.Height).Iter(y => CopyRow(Frame, coded.Alpha, y, MemoryMarshal.Cast<RgbaVector, Vector4>(image.DangerousGetPixelRowMemory(y).Span)));
                })
                from saved in IO.liftAsync(environment => image.SaveAsync(stream, coded.Encoder, environment.Token).ToUnit())
                select saved)
                .Bracket()
                | @catch(static error => error.HasException<SixLabors.ImageSharp.ImageFormatException>(), error => IO.fail<Unit>(Fault.Of(ImagingReason.Refused, (Codec, Frame.Extent), inner: error)));
    }

    public sealed record Tiff(PixelFrame Frame, OutputDepth Depth, Option<ColorEncoding> Encoding, bool Alpha) : ImageFile {
        public override IO<Unit> Write(FileMetadata metadata, Stream stream)
            => Scanlines(stream, Frame, Depth, Alpha, metadata, RgbFields(Depth, Encoding, metadata), []);
    }

    public sealed record Dng(PixelFrame Frame, Gamut Gamut, string CameraModel, Option<float> Exposure, Option<UnitsNet.Length> FocalLength, Option<float> Aperture) : ImageFile {
        private static readonly float[] s_neutral = [1f, 1f, 1f];
        private static readonly Seq<TiffFieldInfo> s_optics = [
            new(TiffTag.EXIF_FNUMBER, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: true, passCount: false, "FNumber"),
            new(TiffTag.EXIF_FOCALLENGTH, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: true, passCount: false, "FocalLength"),
        ];

        public override IO<Unit> Write(FileMetadata metadata, Stream stream)
            => IO.lift(Fault.Unless(
                Exposure.ForAll(static stops => float.Abs(stops) < int.MaxValue) && FocalLength.ForAll(static focal => (double)focal.Millimeters is >= 0d and < int.MaxValue) && Aperture.ForAll(static stop => stop is >= 0f and < int.MaxValue),
                ImagingReason.Range, (Exposure, FocalLength, Aperture)))
            .Bind(_ => Scanlines(stream, Frame, OutputDepth.Float32, alpha: false, metadata, [
                (TiffTag.SUBFILETYPE, [0]),
                (TiffTag.PHOTOMETRIC, [(Photometric)TiffPhotometricInterpretation.LinearRaw]),
                (TiffTag.COMPRESSION, [Compression.NONE]),
                (TiffTag.UNIQUECAMERAMODEL, [CameraModel]),
                .. Seq(TiffTag.DNGVERSION, TiffTag.DNGBACKWARDVERSION).Map(static tag => (tag, new object[] { new byte[] { 1, 4, 0, 0 } })),
                (TiffTag.COLORMATRIX1, [9, Enumerable.Range(0, 9).Select(at => Gamut.FromXyz[at % 3, at / 3]).ToArray()]),
                (TiffTag.CALIBRATIONILLUMINANT1, [(short)21]),
                (TiffTag.ASSHOTNEUTRAL, [3, s_neutral]),
                .. Exposure.Map(static stops => (TiffTag.BASELINEEXPOSURE, new object[] { stops })).ToSeq(),
                .. FocalLength.Map(static focal => (TiffTag.EXIF_FOCALLENGTH, new object[] { (float)focal.Millimeters })).ToSeq(),
                .. Aperture.Map(static stop => (TiffTag.EXIF_FNUMBER, new object[] { stop })).ToSeq(),
            ], s_optics));
    }

    // --- [READING]

    public static ColorEncoding ReadEncoding { get; } = new(Gamut.StandardRgb, Transfer.Gamma.Srgb);

    public static IO<PixelFrame> Read(string path, Option<string> layer = default)
        => use(() => new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, FileOptions.Asynchronous))
            .Bind(stream => iff(IO.lift(() => Claimed(stream)), Loaded(stream, layer), Decoded(stream, path)).As())
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<PixelFrame>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    // --- [RASTER]

    private static IO<PixelFrame> Decoded(Stream stream, string path)
        => (from info in IO.liftAsync(environment => SixLabors.ImageSharp.Image.IdentifyAsync(Decoding, stream, environment.Token))
            from rewound in IO.lift(() => stream.Seek(0, SeekOrigin.Begin))
            from image in iff(
                toSeq(info.FrameMetadataCollection).Head.Exists(static frame =>
                    frame.ExifProfile is { } exif && exif.TryGetValue(ExifTag.SampleFormat, out IExifValue<ushort[]>? format) && format.Value is [(ushort)SampleFormat.IEEEFP, ..]),
                Tagged(stream, path),
                use(IO.liftAsync(environment => SixLabors.ImageSharp.Image.LoadAsync<RgbaVector>(Decoding, stream, environment.Token)))).As()
            from converted in Converted(image, path)
            from oriented in IO.lift(() => image.Mutate(static context => context.AutoOrient()))
            from size in IO.lift(PixelExtent.Validated(image.Width, image.Height))
            select new PixelFrame(Point.Empty, size, size, block => image.CopyPixelDataTo(MemoryMarshal.Cast<float, RgbaVector>(block))))
            .Bracket()
            | @catch(
                static error => error.HasException<SixLabors.ImageSharp.UnknownImageFormatException>() || error.HasException<NotSupportedException>(),
                error => IO.fail<PixelFrame>(Fault.Of(ImagingReason.UnknownFormat, path, inner: error)));

    private static IO<SixLabors.ImageSharp.Image<RgbaVector>> Tagged(Stream stream, string path)
        => use(IO.lift(() => Optional(BitMiracle.LibTiff.Classic.Tiff.ClientOpen(path, "r", stream, new BorrowedTiffStream())).ToFin(Fault.Of(ImagingReason.Refused, path))))
            .Bind(tiff => tiff.GetFieldDefaulted(TiffTag.BITSPERSAMPLE)[0].ToInt() switch {
                16 => Floated<Half>(tiff, path),
                32 => Floated<float>(tiff, path),
                64 => Floated<double>(tiff, path),
                var bits => IO.fail<SixLabors.ImageSharp.Image<RgbaVector>>(Fault.Of(ImagingReason.Unsupported, (path, bits))),
            });

    private static IO<SixLabors.ImageSharp.Image<RgbaVector>> Floated<T>(BitMiracle.LibTiff.Classic.Tiff tiff, string path) where T : unmanaged, INumberBase<T> {
        Func<TiffTag, int> field = tag => tiff.GetFieldDefaulted(tag)[0].ToInt();
        (int width, int height, int samples, Photometric photometric) = (field(TiffTag.IMAGEWIDTH), field(TiffTag.IMAGELENGTH), field(TiffTag.SAMPLESPERPIXEL), (Photometric)field(TiffTag.PHOTOMETRIC));
        int interleaved = (PlanarConfig)field(TiffTag.PLANARCONFIG) is PlanarConfig.SEPARATE ? 1 : samples;
        (int Across, int Down, int Size, Func<int, int, short, int> At, Func<int, byte[], int> Read) block = tiff.IsTiled()
            ? (field(TiffTag.TILEWIDTH), field(TiffTag.TILELENGTH), tiff.TileSize(), (left, top, plane) => tiff.ComputeTile(left, top, 0, plane), (index, bytes) => tiff.ReadEncodedTile(index, bytes, 0, -1))
            : (width, tiff.StripSize() / tiff.ScanlineSize(), tiff.StripSize(), (_, top, plane) => tiff.ComputeStrip(top, plane), (index, bytes) => tiff.ReadEncodedStrip(index, bytes, 0, -1));
        Fin<int> colors = (photometric, samples) switch {
            (Photometric.RGB, >= 3) => 3,
            (Photometric.MINISBLACK, >= 1) => 1,
            _ => Fault.Of(ImagingReason.Unsupported, (path, photometric, samples)),
        };
        return from color in IO.lift(colors)
               let alpha = (tiff.GetField(TiffTag.EXTRASAMPLES) is [_, { Value: ExtraSample[] extras }] ? toSeq(extras) : [])
                   .Map((kind, index) => (Kind: kind, Sample: color + index))
                   .Find(held => held.Sample < samples && held.Kind is ExtraSample.ASSOCALPHA or ExtraSample.UNASSALPHA)
               let lanes = Seq(0, 1, 2).Map(component => (Sample: component % color, Component: component)) + alpha.Map(static held => (held.Sample, Component: 3)).ToSeq()
               from image in use(() => new SixLabors.ImageSharp.Image<RgbaVector>(width, height, new RgbaVector(0f, 0f, 0f, 1f)))
               from token in cancelToken
               let bytes = new byte[block.Size]
               from read in IO.lift(toSeq(
                       from top in Enumerable.Sequence(0, height - 1, block.Down)
                       from left in Enumerable.Sequence(0, width - 1, block.Across)
                       from plane in Enumerable.Range(0, samples / interleaved)
                       select (Top: top, Left: left, Plane: plane, Index: block.At(left, top, (short)plane), Rows: int.Min(block.Down, height - top), Count: int.Min(block.Across, width - left)))
                   .FoldM(unit, (_, at) =>
                       from live in guard(!token.IsCancellationRequested, Errors.Cancelled).ToFin()
                       from filled in Fault.Unless(block.Read(at.Index, bytes) >= 0, ImagingReason.Refused, path, at.Index)
                       select lanes.Filter(lane => lane.Sample / interleaved == at.Plane).Iter(lane => Range(0, at.Rows).Iter(row => Tensor.ConvertTruncating(
                           new ReadOnlyTensorSpan<T>(MemoryMarshal.Cast<byte, T>(bytes.AsSpan()), [block.Down, block.Across, interleaved])
                               .Slice(row..(row + 1), ..at.Count, (lane.Sample % interleaved)..((lane.Sample % interleaved) + 1)),
                           new TensorSpan<float>(MemoryMarshal.Cast<RgbaVector, float>(image.DangerousGetPixelRowMemory(at.Top + row).Span), [1, width, 4])
                               .Slice(.., at.Left..(at.Left + at.Count), lane.Component..(lane.Component + 1))))))
                   .As())
               from straight in when(
                   alpha.Exists(static held => held.Kind is ExtraSample.ASSOCALPHA),
                   IO.lift(() => Range(0, height).Iter(y => Unassociated(MemoryMarshal.Cast<RgbaVector, Vector4>(image.DangerousGetPixelRowMemory(y).Span))))).As()
               from described in IO.lift(() => {
                   ExifProfile oriented = new();
                   oriented.SetValue(ExifTag.Orientation, (ushort)field(TiffTag.ORIENTATION));
                   image.Metadata.ExifProfile = oriented;
                   return Optional(tiff.GetField(TiffTag.ICCPROFILE)).Filter(static held => held.Length > 1).Iter(held => image.Metadata.IccProfile = new IccProfile(held[1].GetBytes()));
               })
               select image;
    }

    private static DecoderOptions Decoding { get; } = new() { MaxFrames = 1, SegmentIntegrityHandling = SegmentIntegrityHandling.Strict, ColorProfileHandling = ColorProfileHandling.Preserve };

    private static IO<Unit> Converted(SixLabors.ImageSharp.Image<RgbaVector> image, string path)
        => Optional(image.Metadata.CicpProfile).Match(
            Some: cicp => IO.lift(ColorEncoding.Of(cicp)).Bind(encoding => encoding.Transfer is Transfer.Pq or Transfer.Hlg
                ? IO.lift(() => Converted(image, encoding))
                : IO.lift(encoding.Icc().ToFin(Fault.Of(ImagingReason.Unsupported, (path, encoding.Transfer)))).Bind(profile => Converted(image, profile))),
            None: () => image.Metadata.IccProfile is { } profile ? Converted(image, profile) : IO.pure(unit));

    private static IO<Unit> Converted(SixLabors.ImageSharp.Image<RgbaVector> image, IccProfile profile)
        => (from target in IO.lift(ReadEncoding.Icc().ToFin(Fault.Of(ImagingReason.Unsupported, ReadEncoding.Transfer)))
            let converter = new ColorProfileConverter(new ColorConversionOptions { SourceIccProfile = profile, TargetIccProfile = target })
            from colors in use(() => MemoryOwner<Rgb>.Allocate(image.Width))
            from converted in IO.lift(() => Range(0, image.Height).Iter(y => {
                Span<Vector4> row = MemoryMarshal.Cast<RgbaVector, Vector4>(image.DangerousGetPixelRowMemory(y).Span);
                Rgb.FromScaledVector4(row, colors.Span);
                converter.Convert(colors.Span, colors.Span);
                MemoryMarshal.Cast<Rgb, float>(colors.Span).AsSpan2D(row.Length, 3).CopyTo(MemoryMarshal.Cast<Vector4, float>(row).AsSpan2D(row.Length, 4)[.., ..3]);
            }))
            select converted).Bracket();

    private static void Converted(SixLabors.ImageSharp.Image<RgbaVector> image, ColorEncoding encoding) {
        Wacton.Unicolour.DynamicRange range = encoding.Transfer.Range;
        bool hlg = encoding.Transfer is Transfer.Hlg;
        double sceneScale = hlg ? 1d / Rec2100Hlg.ToLinear(1d, range) : 1d;
        Func<float, float> linear = hlg
            ? code => (float)(Rec2100Hlg.ToLinear(code, range) * sceneScale)
            : code => (float)Rec2100Pq.ToLinear(code, range);
        float gamma = 1.2f + (0.42f * float.Log10((float)(range.MaxLuminance / Wacton.Unicolour.DynamicRange.High.MaxLuminance)));
        float scale = (float)((hlg ? range.MaxLuminance : range.WhiteLuminance) / ReadEncoding.Transfer.Range.WhiteLuminance);
        Matrix4x4 gamut = encoding.Gamut.MatrixTo(ReadEncoding.Gamut) * Matrix4x4.CreateScale(scale);
        Range(0, image.Height).Iter(y => {
            foreach (ref Vector4 pixel in MemoryMarshal.Cast<RgbaVector, Vector4>(image.DangerousGetPixelRowMemory(y).Span)) {
                Vector3 scene = new(linear(pixel.X), linear(pixel.Y), linear(pixel.Z));
                Vector3 rgb = Vector3.Transform(hlg ? scene * float.Pow(Vector3.Dot(scene, encoding.Gamut.Luminance), gamma - 1f) : scene, gamut);
                pixel = new((float)StandardRgb.FromLinear(rgb.X), (float)StandardRgb.FromLinear(rgb.Y), (float)StandardRgb.FromLinear(rgb.Z), pixel.W);
            }
        });
    }

    // --- [WRITING]

    private static Fin<PixelFrame> Canvas(Seq<PixelFrame> frames, bool windowed)
        => from canvas in frames.Head.ToFin(Fault.Of(ImagingReason.NoSamples, frames.Count))
           from matched in frames.Map(static (frame, index) => (Frame: frame, Index: index))
               .Traverse(entry => Fault.Unless(entry.Frame.Extent == canvas.Extent && (!windowed || entry.Frame.Window == canvas.Window), ImagingReason.Mismatch, (entry.Frame.Window, entry.Frame.Extent), entry.Index))
               .As()
           select canvas;

    private static void CopyRow(PixelFrame frame, bool alpha, int y, Span<Vector4> line) {
        Rectangle visible = Rectangle.Intersect(frame.Window, new Rectangle(0, y, frame.Extent.Width, 1));
        line.Clear();
        (alpha ? s_kept : Associated)(visible.Height > 0 ? frame.View.Span.GetRowSpan(y - frame.Origin.Y).Slice(visible.Left - frame.Origin.X, visible.Width) : [], line[visible.Left..visible.Right]);
    }

    private static Seq<(TiffTag Tag, object[] Values)> RgbFields(OutputDepth depth, Option<ColorEncoding> encoding, FileMetadata metadata) => [
        (TiffTag.PHOTOMETRIC, [Photometric.RGB]),
        (TiffTag.COMPRESSION, [Compression.ADOBE_DEFLATE]),
        (TiffTag.PREDICTOR, [(depth.Levels.IsNone, depth.Bits % 8) switch { (true, _) => Predictor.FLOATINGPOINT, (false, 0) => Predictor.HORIZONTAL, (false, _) => Predictor.NONE }]),
        .. encoding.Bind(held => held.Icc(metadata.Created)).Map(static profile => profile.ToByteArray()).Map(static bytes => (TiffTag.ICCPROFILE, new object[] { bytes.Length, bytes })).ToSeq(),
    ];

    private static IO<Unit> Scanlines(Stream stream, PixelFrame frame, OutputDepth depth, bool alpha, FileMetadata metadata, Seq<(TiffTag Tag, object[] Values)> fields, Seq<TiffFieldInfo> custom) {
        int channels = alpha ? 4 : 3;
        Seq<(TiffTag Tag, object[] Values)> directory = [
            (TiffTag.IMAGEWIDTH, [frame.Extent.Width]),
            (TiffTag.IMAGELENGTH, [frame.Extent.Height]),
            (TiffTag.BITSPERSAMPLE, [depth.Bits]),
            (TiffTag.SAMPLESPERPIXEL, [channels]),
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
                from line in use(() => MemoryOwner<byte>.Allocate(tiff.ScanlineSize()))
                from pixels in use(() => MemoryOwner<Vector4>.Allocate(frame.Extent.Width))
                from samples in use(() => MemoryOwner<float>.Allocate(channels * frame.Extent.Width))
                let segment = line.DangerousGetArray()
                from written in IO.lift(Fin<Unit> (environment) => toSeq(Range(0, frame.Extent.Height)).FoldM(unit, (_, y) => {
                    CopyRow(frame, alpha, y, pixels.Span);
                    MemoryMarshal.Cast<Vector4, float>(pixels.Span).AsSpan2D(frame.Extent.Width, 4)[.., ..channels].CopyTo(samples.Span.AsSpan2D(frame.Extent.Width, channels));
                    depth.Encode(samples.Span, line.Span);
                    return guard(!environment.Token.IsCancellationRequested, Errors.Cancelled).ToFin().Bind(_ => Fault.Unless(tiff.WriteScanline(segment.Array, segment.Offset, y, 0), ImagingReason.Refused, frame.Extent, y));
                }).As())
                from flushed in IO.lift(Fault.Unless(tiff.Flush(), ImagingReason.Refused, frame.Extent))
                select flushed).Bracket();
    }

    // --- [ALPHA]

    private static readonly Action<ReadOnlySpan<Vector4>, Span<Vector4>> s_kept = static (straight, kept) => straight.CopyTo(kept);

    public static void Unassociated(Span<Vector4> pixels) {
        foreach (ref Vector4 pixel in pixels)
            pixel /= Weight(pixel);
    }

    private static void Associated(ReadOnlySpan<Vector4> straight, Span<Vector4> associated) {
        for (int x = 0; x < straight.Length; x++)
            associated[x] = straight[x] * Weight(straight[x]);
    }

    private static Vector4 Weight(Vector4 pixel) {
        Vector4 alpha = new(new Vector3(pixel.W), 1f);
        return Vector4.ConditionalSelect(Vector4.GreaterThan(alpha, Vector4.Zero) & Vector4.LessThan(alpha, Vector4.One), alpha, Vector4.One);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class BorrowedTiffStream : TiffStream {
    public override void Close(object clientData) { }
}
