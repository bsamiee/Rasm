using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Text;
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
using SixLabors.ImageSharp.Metadata;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;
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
            Scanlines(stream, Frame, Depth, Alpha, metadata, RgbFields(Depth, Encoding, metadata), []);
    }

    public sealed record Dng(PixelFrame Frame, Gamut Gamut, string CameraModel, Option<float> Exposure, Option<Length> FocalLength, Option<float> Aperture) : ImageFile {
        private const Photometric LinearRaw = (Photometric)34892;
        private const short D65 = 21;
        private static readonly float[] s_neutral = [1f, 1f, 1f];
        private static readonly Seq<TiffFieldInfo> s_optics = [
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
                (TiffTag.ASSHOTNEUTRAL, [3, s_neutral]),
                .. Exposure.Map(static stops => (TiffTag.BASELINEEXPOSURE, new object[] { stops })).ToSeq(),
                .. FocalLength.Map(static focal => (TiffTag.EXIF_FOCALLENGTH, new object[] { (float)focal.Millimeters })).ToSeq(),
                .. Aperture.Map(static stop => (TiffTag.EXIF_FNUMBER, new object[] { stop })).ToSeq(),
            ], s_optics)
            select written;
    }

    // --- [READING]

    public static ColorEncoding ReadEncoding { get; } = new(Gamut.StandardRgb, Transfer.Gamma.Srgb);

    public static IO<PixelFrame> Read(string path, Option<string> layer = default) =>
        (from stream in use(() => new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, FileOptions.Asynchronous))
         from exr in IO.lift(() => Claimed(stream))
         from read in exr ? Loaded(stream, layer) : Decoded(stream, path)
         select read)
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<PixelFrame>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    // --- [RASTER]

    private static IO<PixelFrame> Decoded(Stream stream, string path) =>
        (from info in IO.liftAsync(environment => SixLabors.ImageSharp.Image.IdentifyAsync(Decoding, stream, environment.Token))
         let floating = toSeq(info.FrameMetadataCollection).Head.Exists(static frame =>
             frame.ExifProfile is { } exif && exif.TryGetValue(ExifTag.SampleFormat, out IExifValue<ushort[]>? format) && format.Value is [(ushort)SampleFormat.IEEEFP, ..])
         from rewound in IO.lift(() => stream.Seek(0, SeekOrigin.Begin))
         from frame in (
                 from image in floating
                     ? Tagged(stream, path)
                     : use(IO.liftAsync(environment => SixLabors.ImageSharp.Image.LoadAsync<RgbaVector>(Decoding, stream, environment.Token)))
                 from source in IO.lift(Source(image.Metadata, path))
                 from target in IO.lift(ReadEncoding.Icc().ToFin(Fault.Of(ImagingReason.Unsupported, ReadEncoding.Transfer)))
                 from converted in IO.lift(() => source.Iter(profile => Converted(image, new ColorProfileConverter(new ColorConversionOptions { SourceIccProfile = profile, TargetIccProfile = target }))))
                 from oriented in IO.lift(() => image.Mutate(static context => context.AutoOrient()))
                 from size in IO.lift(PixelExtent.Validated(image.Width, image.Height))
                 select new PixelFrame(Point.Empty, size, size, block => image.CopyPixelDataTo(MemoryMarshal.Cast<float, RgbaVector>(block))))
             .Bracket()
         select frame)
            | @catch(
                static error => error.HasException<SixLabors.ImageSharp.UnknownImageFormatException>() || error.HasException<NotSupportedException>(),
                error => IO.fail<PixelFrame>(Fault.Of(ImagingReason.UnknownFormat, path, inner: error)));

    private static IO<SixLabors.ImageSharp.Image<RgbaVector>> Tagged(Stream stream, string path) =>
        from tiff in use(IO.lift(() => Optional(BitMiracle.LibTiff.Classic.Tiff.ClientOpen(path, "r", stream, new BorrowedTiffStream())).ToFin(Fault.Of(ImagingReason.Refused, path))))
        from image in tiff.GetFieldDefaulted(TiffTag.BITSPERSAMPLE)[0].ToInt() switch {
            16 => Floated<Half>(tiff, path),
            32 => Floated<float>(tiff, path),
            64 => Floated<double>(tiff, path),
            var bits => IO.fail<SixLabors.ImageSharp.Image<RgbaVector>>(Fault.Of(ImagingReason.Unsupported, (path, bits))),
        }
        select image;

    private static IO<SixLabors.ImageSharp.Image<RgbaVector>> Floated<T>(BitMiracle.LibTiff.Classic.Tiff tiff, string path) where T : unmanaged, INumberBase<T> {
        (int width, int height, int samples) = (tiff.GetField(TiffTag.IMAGEWIDTH)[0].ToInt(), tiff.GetField(TiffTag.IMAGELENGTH)[0].ToInt(), tiff.GetFieldDefaulted(TiffTag.SAMPLESPERPIXEL)[0].ToInt());
        Photometric photometric = (Photometric)tiff.GetField(TiffTag.PHOTOMETRIC)[0].ToInt();
        bool separate = (PlanarConfig)tiff.GetFieldDefaulted(TiffTag.PLANARCONFIG)[0].ToInt() is PlanarConfig.SEPARATE;
        bool tiled = tiff.IsTiled();
        (int across, int down, int stride) = tiled
            ? (tiff.GetField(TiffTag.TILEWIDTH)[0].ToInt(), tiff.GetField(TiffTag.TILELENGTH)[0].ToInt(), tiff.TileRowSize())
            : (width, tiff.StripSize() / tiff.ScanlineSize(), tiff.ScanlineSize());
        int color = photometric is Photometric.RGB ? 3 : 1;
        int interleaved = separate ? 1 : samples;
        Option<(ExtraSample Kind, int Sample)> alpha = tiff.GetField(TiffTag.EXTRASAMPLES) is [_, { Value: ExtraSample[] extras }]
            ? toSeq(extras).Map((kind, index) => (Kind: kind, Sample: color + index))
                .Find(held => held.Sample < samples && held.Kind is ExtraSample.ASSOCALPHA or ExtraSample.UNASSALPHA)
            : None;
        Seq<(int Sample, int Component)> sampled = [.. Seq(0, 1, 2).Map(component => (color is 3 ? component : 0, component)), .. alpha.Map(static held => (held.Sample, 3)).ToSeq()];
        Seq<(int Plane, int Column, int Component)> rows = sampled.Map(held => separate ? (held.Sample, 0, held.Component) : (0, held.Sample, held.Component)).Strict();
        return photometric is not (Photometric.RGB or Photometric.MINISBLACK) || samples < color
            ? IO.fail<SixLabors.ImageSharp.Image<RgbaVector>>(Fault.Of(ImagingReason.Unsupported, (path, photometric, samples)))
            : from image in use(IO.lift(() => new SixLabors.ImageSharp.Image<RgbaVector>(width, height, new RgbaVector(0f, 0f, 0f, 1f))))
              from _ in IO.lift(Fin<Unit> (environment) => Filled(image, environment.Token))
              select image;

        Fin<Unit> Filled(SixLabors.ImageSharp.Image<RgbaVector> image, CancellationToken token) {
            byte[] block = new byte[tiled ? tiff.TileSize() : tiff.StripSize()];
            float[] values = new float[across * interleaved];
            Fin<Seq<Unit>> read = toSeq(
                    from top in Enumerable.Range(0, (height + down - 1) / down)
                    from left in Enumerable.Range(0, (width + across - 1) / across)
                    from plane in Enumerable.Range(0, separate ? samples : 1)
                    select (Top: top * down, Left: left * across, Plane: (short)plane))
                .TraverseM(at => Decoded(image, block, values, at, token))
                .As();
            if (alpha.Exists(static held => held.Kind is ExtraSample.ASSOCALPHA))
                image.ProcessPixelRows(Unassociated);
            ExifProfile oriented = new();
            oriented.SetValue(ExifTag.Orientation, (ushort)tiff.GetFieldDefaulted(TiffTag.ORIENTATION)[0].ToInt());
            image.Metadata.ExifProfile = oriented;
            Optional(tiff.GetField(TiffTag.ICCPROFILE)).Filter(static field => field.Length > 1).Iter(field => image.Metadata.IccProfile = new IccProfile(field[1].GetBytes()));
            return read.Map(static _ => unit);
        }

        Fin<Unit> Decoded(SixLabors.ImageSharp.Image<RgbaVector> image, byte[] block, float[] values, (int Top, int Left, short Plane) at, CancellationToken token) {
            if (token.IsCancellationRequested)
                return Errors.Cancelled;
            int index = tiled ? tiff.ComputeTile(at.Left, at.Top, 0, at.Plane) : tiff.ComputeStrip(at.Top, at.Plane);
            if ((tiled ? tiff.ReadEncodedTile(index, block, 0, -1) : tiff.ReadEncodedStrip(index, block, 0, -1)) < 0)
                return Fault.Of(ImagingReason.Refused, path, index);
            int count = int.Min(across, width - at.Left);
            for (int row = 0; row < int.Min(down, height - at.Top); row++) {
                TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, T>(block.AsSpan(row * stride, count * interleaved * Unsafe.SizeOf<T>())), values.AsSpan(0, count * interleaved));
                Span2D<float> pixels = MemoryMarshal.Cast<RgbaVector, float>(image.DangerousGetPixelRowMemory(at.Top + row).Span.Slice(at.Left, count)).AsSpan2D(count, 4);
                foreach ((int _, int column, int component) in rows.Filter(held => held.Plane == at.Plane))
                    values.AsSpan(0, count * interleaved).AsSpan2D(count, interleaved).GetColumn(column).CopyTo(pixels.GetColumn(component));
            }
            return unit;
        }
    }

    private static DecoderOptions Decoding => new() { MaxFrames = 1, SegmentIntegrityHandling = SegmentIntegrityHandling.Strict, ColorProfileHandling = ColorProfileHandling.Preserve };

    private static Fin<Option<IccProfile>> Source(ImageMetadata metadata, string path) =>
        Optional(metadata.CicpProfile).Match(
            Some: cicp => ColorEncoding.Of(cicp).Bind(encoding => encoding.Icc().ToFin(Fault.Of(ImagingReason.Unsupported, (path, encoding.Transfer)))).Map(Some),
            None: () => Optional(metadata.IccProfile));

    private static void Converted(SixLabors.ImageSharp.Image<RgbaVector> image, ColorProfileConverter converter) =>
        image.ProcessPixelRows(pixels => {
            using SpanOwner<SixLabors.ImageSharp.ColorProfiles.Rgb> colors = SpanOwner<SixLabors.ImageSharp.ColorProfiles.Rgb>.Allocate(pixels.Width);
            using SpanOwner<SixLabors.ImageSharp.ColorProfiles.Rgb> matched = SpanOwner<SixLabors.ImageSharp.ColorProfiles.Rgb>.Allocate(pixels.Width);
            for (int y = 0; y < pixels.Height; y++) {
                Span<Vector4> row = MemoryMarshal.Cast<RgbaVector, Vector4>(pixels.GetRowSpan(y));
                SixLabors.ImageSharp.ColorProfiles.Rgb.FromScaledVector4(row, colors.Span);
                converter.Convert(colors.Span, matched.Span);
                for (int x = 0; x < row.Length; x++)
                    row[x] = new Vector4(matched.Span[x].ToScaledVector4().AsVector3(), row[x].W);
            }
        });

    // --- [WRITING]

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

    private static Seq<(TiffTag Tag, object[] Values)> RgbFields(OutputDepth depth, Option<ColorEncoding> encoding, FileMetadata metadata) => [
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

    // --- [ALPHA]

    public static void Unassociated(Span<Vector4> pixels) {
        for (int x = 0; x < pixels.Length; x++) {
            (Vector128<float> lanes, Vector128<float> alpha, Vector128<float> partial) = Partial(pixels[x]);
            pixels[x] = Vector128.ConditionalSelect(partial, lanes / alpha, lanes).AsVector4();
        }
    }

    private static void Unassociated(SixLabors.ImageSharp.PixelAccessor<RgbaVector> pixels) {
        for (int y = 0; y < pixels.Height; y++)
            Unassociated(MemoryMarshal.Cast<RgbaVector, Vector4>(pixels.GetRowSpan(y)));
    }

    private static void Associated(ReadOnlySpan<Vector4> straight, Span<Vector4> associated) {
        for (int x = 0; x < straight.Length; x++) {
            (Vector128<float> lanes, Vector128<float> alpha, Vector128<float> partial) = Partial(straight[x]);
            associated[x] = Vector128.ConditionalSelect(partial, lanes * alpha, lanes).AsVector4();
        }
    }

    private static (Vector128<float> Lanes, Vector128<float> Alpha, Vector128<float> Partial) Partial(Vector4 pixel) {
        Vector128<float> lanes = pixel.AsVector128();
        Vector128<float> alpha = Vector128.Shuffle(lanes, Vector128.Create(3));
        return (lanes, alpha, Vector128.GreaterThan(alpha, Vector128<float>.Zero) & Vector128.LessThan(alpha, Vector128<float>.One) & Vector128.Create(-1, -1, -1, 0).AsSingle());
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class BorrowedTiffStream : TiffStream {
    public override void Close(object clientData) { }
}
