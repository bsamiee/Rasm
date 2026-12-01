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
using SixLabors.ImageSharp.Formats;
using SixLabors.ImageSharp.Formats.Jpeg;
using SixLabors.ImageSharp.Formats.Png;
using SixLabors.ImageSharp.Formats.Png.Chunks;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;
using TinyEXR;
using TinyEXR.IO;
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

    // --- [READING]

    private static readonly ReaderOptions Whole = new(new ReaderLimits(
        maximumHeaderByteCount: long.MaxValue, maximumParts: int.MaxValue, maximumAttributesPerPart: int.MaxValue, maximumTotalAttributes: int.MaxValue,
        maximumChannelsPerPart: int.MaxValue, maximumAttributeByteCount: int.MaxValue, maximumTotalAttributeByteCount: long.MaxValue, maximumBlocksPerPart: int.MaxValue,
        maximumTotalBlocks: long.MaxValue, maximumOffsetTableByteCount: long.MaxValue, maximumDimension: long.MaxValue, maximumCompressedBlockByteCount: int.MaxValue,
        maximumUncompressedBlockByteCount: int.MaxValue, maximumMaterializedByteCount: long.MaxValue, maximumDeepSampleCount: long.MaxValue));
    private static readonly FrozenDictionary<string, (int Family, int Component)> Roles = new (string Name, int Family, int Component)[] {
        ("R", 0, 0), ("Red", 0, 0), ("G", 0, 1), ("Green", 0, 1), ("B", 0, 2), ("Blue", 0, 2), ("A", 0, 3), ("Alpha", 0, 3),
        ("X", 1, 0), ("Y", 1, 1), ("Z", 1, 2), ("Depth", 1, 2), ("W", 1, 3),
        ("U", 2, 0), ("V", 2, 1),
    }.ToFrozenDictionary(static row => row.Name, static row => (row.Family, row.Component), StringComparer.OrdinalIgnoreCase);

    public static IO<PixelFrame> Read(string path, Option<string> layer = default) =>
        (from stream in use(() => new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, FileOptions.Asynchronous))
         from exr in IO.lift(() => Claimed(stream))
         from read in exr ? Loaded(stream, layer) : Decoded(stream, path)
         select read)
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<PixelFrame>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    private static bool Claimed(Stream stream) {
        Span<byte> magic = stackalloc byte[sizeof(uint)];
        int count = stream.ReadAtLeast(magic, magic.Length, throwOnEndOfStream: false);
        stream.Position = 0;
        return ExrFile.IsExr(magic[..count]);
    }

    // --- [EXR]

    private static IO<PixelFrame> Loaded(Stream stream, Option<string> layer) =>
        (from source in use(() => new StreamDataSource(stream, leaveOpen: true))
         from reader in use(() => ExrReader.OpenAsyncSource(source, Whole))
         from parsed in IO.liftVAsync(environment => reader.ParseHeaderAsync(environment.Token))
         from chosen in IO.lift(Opened(parsed).Bind(_ => Chosen(toSeq(Range(0, reader.NumParts)).Map(reader.GetHeader), layer)))
         from part in IO.liftVAsync(environment => reader.ReadPartAsync(chosen.Index, environment.Token))
         from read in IO.lift(Opened(part.Operation).Bind(_ => Optional(part.Value).ToFin(Fault.Of(ImagingReason.Refused, part.Status))).Bind(held => Layer(held, chosen.Channels)))
         select read).Bracket();

    private static Fin<Unit> Opened(ReaderResult result) =>
        result.IsSuccess ? unit : Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));

    private static Fin<(int Index, Seq<(Channel Channel, string Name)> Channels)> Chosen(Seq<Header> headers, Option<string> layer) =>
        headers.Map(static (header, index) => (Index: index, Header: header))
            .Bind(part => LayersOf(part.Header).Filter(held => layer.IsNone || held.Layer == layer).Map(held => (part.Index, part.Header, held.Channels)))
            .Filter(static held => Rows(held.Channels.Map(static channel => channel.Name)).IsSome) switch {
                var answering => answering.Find(static held => !held.Header.IsDeep).Map(static held => (held.Index, held.Channels))
                    .ToFin(answering.Head.Match(Some: static held => Fault.Of(ImagingReason.Unsupported, held.Header.Name), None: () => Fault.Of(ImagingReason.Empty, layer))),
            };

    private static Seq<(Option<string> Layer, Seq<(Channel Channel, string Name)> Channels)> LayersOf(Header header) =>
        toSeq(toSeq(header.Channels)
            .Map(static channel => (Channel: channel, Dot: channel.Name.LastIndexOf('.')))
            .GroupBy(static held => held.Dot > 0 ? Some(held.Channel.Name[..held.Dot]) : Option<string>.None)
            .OrderBy(static layer => layer.Key.IsSome)
            .Select(static layer => (Layer: layer.Key, Channels: toSeq(layer.Select(static held => (held.Channel, Name: held.Channel.Name[(held.Dot + 1)..]))))));

    private static Option<(Seq<(int Component, int Channel)> Rows, bool Associated)> Rows(Seq<string> names) =>
        toSeq(names.Choose(static (channel, name) => Roles.TryGetValue(name, out (int Family, int Component) role) ? Some((role.Family, role.Component, Channel: channel)) : None)
            .OrderBy(static row => row.Family)
            .DistinctBy(static row => row.Component)) switch {
                [] => None,
                var filled => Some((
                    (filled.Filter(static row => row.Component < 3) is [var lone]
                        ? filled + Seq(0, 1, 2).Filter(component => component != lone.Component).Map(component => lone with { Component = component })
                        : filled).Map(static row => (row.Component, row.Channel)),
                    filled.Exists(static row => row is { Family: 0, Component: 3 }))),
            };

    private static Fin<PixelFrame> Layer(Part part, Seq<(Channel Channel, string Name)> channels) =>
        from level in (part.GetLevel(0, 0) is FlatLevel flat ? Some(flat) : None).ToFin(Fault.Of(ImagingReason.Unsupported, part.Header.Name))
        let kept = new Part(
            new Header(
                PartType.Scanline, part.Header.DataWindow,
                channels.Map(static held => new Channel(held.Name, held.Channel.PixelType, held.Channel.XSampling, held.Channel.YSampling, held.Channel.PerceptuallyLinear)),
                displayWindow: part.Header.DisplayWindow, chromaticities: part.Header.Chromaticities),
            [new FlatLevel(0, 0, level.Region, channels.Map(held => new ChannelBuffer(held.Name, held.Channel.PixelType, level.GetChannel(held.Channel.Name).Data)))],
            isComplete: true)
        let samples = PartConversion.IsLuminanceChroma(kept) ? PartConversion.LuminanceChromaToRgbaFloat(kept) : PartConversion.ToInterleavedFloat(kept)
        let interop = toSeq(part.Header.Attributes).Find(static attribute => attribute is { Name: FileMetadata.InteropId, TypeName: "string" }).Map(static attribute => Encoding.UTF8.GetString(attribute.Data))
        from header in (
                Rows(toSeq(samples.ChannelNames)).ToFin(Fault.Of(ImagingReason.Empty, part.Header.Name)),
                PixelExtent.Validated(int.CreateSaturating(part.Header.DisplayWindow.Width), int.CreateSaturating(part.Header.DisplayWindow.Height)))
            .Apply(static (layout, extent) => (Layout: layout, Extent: extent))
            .As()
        let origin = new Point(part.Header.DataWindow.MinX - part.Header.DisplayWindow.MinX, part.Header.DataWindow.MinY - part.Header.DisplayWindow.MinY)
        let placed = Rectangle.Intersect(new Rectangle(origin, new Size(samples.Width, samples.Height)), new Rectangle(0, 0, header.Extent.Width, header.Extent.Height))
        select new PixelFrame(Point.Empty, header.Extent, header.Extent, block => {
            Span2D<Vector4> canvas = MemoryMarshal.Cast<float, Vector4>(block).AsSpan2D(header.Extent.Height, header.Extent.Width);
            canvas.Clear();
            for (int y = placed.Top; y < placed.Bottom; y++) {
                Span<Vector4> line = canvas.GetRowSpan(y)[placed.Left..placed.Right];
                ReadOnlySpan2D<float> source = samples.Data
                    .Slice((((y - origin.Y) * samples.Width) + (placed.Left - origin.X)) * samples.Channels, placed.Width * samples.Channels)
                    .AsSpan2D(placed.Width, samples.Channels);
                line.Fill(Vector4.UnitW);
                foreach ((int component, int channel) in header.Layout.Rows)
                    source.GetColumn(channel).CopyTo(MemoryMarshal.Cast<Vector4, float>(line).AsSpan2D(placed.Width, 4).GetColumn(component));
                if (header.Layout.Associated && interop != FileMetadata.InteropData)
                    Unassociated(line);
            }
        });

    // --- [RASTER]

    private static IO<PixelFrame> Decoded(Stream stream, string path) =>
        (from info in IO.liftAsync(environment => SixLabors.ImageSharp.Image.IdentifyAsync(Decoding(ColorProfileHandling.Preserve), stream, environment.Token))
         let cicp = Optional(info.Metadata.CicpProfile)
         let floating = toSeq(info.FrameMetadataCollection).Head.Exists(static frame =>
             frame.ExifProfile is { } exif && exif.TryGetValue(ExifTag.SampleFormat, out IExifValue<ushort[]>? format) && format.Value is [(ushort)SampleFormat.IEEEFP, ..])
         from rewound in IO.lift(() => stream.Seek(0, SeekOrigin.Begin))
         from frame in (
                 from image in floating
                     ? Tagged(stream, path)
                     : use(IO.liftAsync(environment => SixLabors.ImageSharp.Image.LoadAsync<RgbaVector>(
                         Decoding(cicp.IsSome ? ColorProfileHandling.Preserve : ColorProfileHandling.Convert), stream, environment.Token)))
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
        Seq<(int Sample, int Component)> sampled = [.. Seq(0, 1, 2).Map(component => (color is 3 ? component : 0, component)), .. samples > color ? Seq((color, 3)) : []];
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
            if (tiff.GetFieldDefaulted(TiffTag.EXTRASAMPLES) is [_, { Value: ExtraSample[] and [ExtraSample.ASSOCALPHA, ..] }] && samples > color)
                image.ProcessPixelRows(Unassociated);
            ExifProfile oriented = new();
            oriented.SetValue(ExifTag.Orientation, (ushort)tiff.GetFieldDefaulted(TiffTag.ORIENTATION)[0].ToInt());
            image.Metadata.ExifProfile = oriented;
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

    private static DecoderOptions Decoding(ColorProfileHandling handling) =>
        new() { MaxFrames = 1, SegmentIntegrityHandling = SegmentIntegrityHandling.Strict, ColorProfileHandling = handling };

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

    // --- [ALPHA]

    private static void Associated(ReadOnlySpan<Vector4> straight, Span<Vector4> associated) {
        for (int x = 0; x < straight.Length; x++) {
            (Vector128<float> lanes, Vector128<float> alpha, Vector128<float> partial) = Partial(straight[x]);
            associated[x] = Vector128.ConditionalSelect(partial, lanes * alpha, lanes).AsVector4();
        }
    }

    private static void Unassociated(SixLabors.ImageSharp.PixelAccessor<RgbaVector> pixels) {
        for (int y = 0; y < pixels.Height; y++)
            Unassociated(MemoryMarshal.Cast<RgbaVector, Vector4>(pixels.GetRowSpan(y)));
    }

    private static void Unassociated(Span<Vector4> pixels) {
        for (int x = 0; x < pixels.Length; x++) {
            (Vector128<float> lanes, Vector128<float> alpha, Vector128<float> partial) = Partial(pixels[x]);
            pixels[x] = Vector128.ConditionalSelect(partial, lanes / alpha, lanes).AsVector4();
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
