using System.Buffers.Binary;
using System.Collections.Generic;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Egami;
using Egami.Colors;
using Egami.Formats;
using Egami.Formats.Avif;
using Egami.Formats.Bmp;
using Egami.Formats.Extended;
using Egami.Formats.Extended.Dpx;
using Egami.Formats.Extended.Raw;
using Egami.Formats.Jpeg;
using Egami.Formats.Png;
using Egami.Formats.Psd;
using Egami.Formats.Radiance;
using Egami.Formats.Tga;
using Egami.Heic;
using Egami.Metadata;
using Egami.Pixels;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp.Advanced;
using SixLabors.ImageSharp.Memory;
using SixLabors.ImageSharp.Metadata.Profiles.Cicp;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using SixLabors.ImageSharp.PixelFormats;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RasterFiles {
    private sealed record Coder(FormatInfo Format, Func<PictureFile.Raster, WriterOptions> Options, Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> Tag);

    private sealed record Source(ImageBytes Bytes, string Path, EgamiContext Context, RasterMetadata Metadata, RasterInfo Info, Option<AlphaConvention> Declared, ReaderOptions Basis);

    private readonly struct Expanding(Vector4 gain, Vector4 offset) : IKernel<Vector4, Vector4> {
        public static Expanding Of(int bits) => new(new Vector4(new Vector3((float.ScaleB(1f, bits) - 1f) / (219f * float.ScaleB(1f, bits - 8))), 1f), new Vector4(new Vector3(-16f / 219f), 0f));

        public Vector4 Invoke(Vector4 source) => source * gain + offset;
    }

    private sealed class Rows(Stream stream, EgamiContext context, ReaderOptions options) : IDisposable {
        private readonly Lock _gate = new();
        private RasterDecoder _decoder = RasterDecoder.Open(stream, context, options);
        private int _next;

        internal PixelLayoutInfo Layout => _decoder.Info.Layout;

        internal ImmutableArray<PixelDamage> Read(Rectangle region, Memory2D<Vector4> canvas, Option<Expanding> limited, CancellationToken token) {
            lock (_gate) {
                if (region.Top < _next) {
                    _decoder.Dispose();
                    stream.Position = 0;
                    _decoder = RasterDecoder.Open(stream, context, options);
                    _next = 0;
                }

                int noted = _decoder.Metadata.Warnings.Count;
                _next += _decoder.SkipRows(region.Top - _next);
                while (_next >= region.Top && _next < region.Bottom) {
                    token.ThrowIfCancellationRequested();
                    int height = int.Min(RowsAtOnce, region.Bottom - _next);
                    Memory2D<Vector4> output = canvas.Slice(_next - region.Top, 0, height, region.Width);
                    Memory<RgbaF32> shared = region.Left is 0 && region.Width == _decoder.Info.Width && output.TryGetMemory(out Memory<Vector4> pixels)
                        ? pixels.Cast<Vector4, RgbaF32>() : default;
                    using Raster<RgbaF32> band = shared.IsEmpty ? Raster.Create<RgbaF32>(_decoder.Info.Width, height, context) : Raster.Wrap(shared, region.Width, height, context: context);
                    int read = _decoder.ReadRows(band);
                    if (read is 0) break;
                    for (int row = 0; shared.IsEmpty && row < read; row++)
                        MemoryMarshal.Cast<RgbaF32, Vector4>(band.Row(row)).Slice(region.Left, region.Width).CopyTo(output.Span.GetRowSpan(row));
                    _next += read;
                }

                limited.Iter(kernel => Range(0, int.Max(0, _next - region.Top)).Iter(y => canvas.Span.GetRowSpan(y).Into(canvas.Span.GetRowSpan(y), kernel)));
                IEnumerable<PixelDamage> warnings = Noted(_decoder.Metadata, noted, region);
                if (_next == region.Bottom) return [.. warnings];

                Rectangle missing = Rectangle.FromLTRB(region.Left, int.Max(region.Top, _next), region.Right, region.Bottom);
                canvas.Span[(missing.Top - region.Top).., ..].Clear();
                return [.. warnings, new PixelDamage(missing, Fault.Of(ImagingReason.Damaged, _next))];
            }
        }

        public void Dispose() => _decoder.Dispose();
    }

    private const int RowsAtOnce = 64;

    private static readonly UTF8Encoding s_strictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);
    private static readonly ExifKey s_offsetTime = new((ushort)ExifTag.OffsetTime, ExifIfd.Exif);

    private static readonly EgamiContext s_context = EgamiContext.Default.WithHeic().WithDpx().WithCineon() with {
        Limits = SafetyLimits.Default with {
            MaxWidth = int.MaxValue,
            MaxHeight = int.MaxValue,
            MaxPixels = long.MaxValue,
            MaxTotalBytes = long.MaxValue,
            MaxMetadataBytes = int.MaxValue,
        },
    };

    private static readonly EgamiContext s_cameras = s_context.WithRaw();
    private static readonly DpxReaderOptions s_basis = new() { Linearize = true };

    private static readonly Lazy<SixLabors.ImageSharp.Configuration> s_unlimited = new(static () => {
        SixLabors.ImageSharp.Configuration configuration = SixLabors.ImageSharp.Configuration.Default.Clone();
        configuration.MemoryAllocator = MemoryAllocator.Create(new MemoryAllocatorOptions { AllocationLimitMegabytes = 1 << 20 });
        return configuration;
    });

    private static readonly FrozenDictionary<ImageFormat, Coder> s_coders = new Dictionary<ImageFormat, Coder> {
        [ImageFormat.Png] = new(PngFormat.Info, static _ => new PngWriterOptions { ParallelCompression = true }, Coded),
        [ImageFormat.Jpeg] = new(JpegFormat.Info, static file => new JpegWriterOptions { Quality = file.Quality }, Profiled),
        [ImageFormat.Heic] = new(HeicFormat.Info, static file => new HeicWriterOptions { Quality = file.Quality, BitDepth = file.Depth.Bits }, Coded),
        [ImageFormat.Avif] = new(AvifFormat.Info, static file => new AvifWriterOptions { Quality = file.Quality, BitDepth = file.Depth.Bits }, Coded),
        [ImageFormat.Radiance] = new(RadianceFormat.Info, static file => new RadianceWriterOptions { Compress = file.RunLength }, static (_, _) => Option<IccProfile>.None),
        [ImageFormat.Bmp] = new(BmpFormat.Info, static file => new BmpWriterOptions { PixelFormat = file.Alpha ? BmpPixelFormat.Bgra32 : BmpPixelFormat.Bgr24 }, Profiled),
        [ImageFormat.Targa] = new(TgaFormat.Info, static file => new TgaWriterOptions { Rle = file.RunLength, PixelFormat = file.Alpha ? TgaPixelFormat.Bgra32 : TgaPixelFormat.Bgr24 }, Implied),
    }.ToFrozenDictionary();

    internal static Seq<string> Extensions { get; } = toSeq(s_cameras.Formats)
        .Filter(static format => format.Reader is not null).Bind(static format => toSeq(format.Extensions)).Map(static extension => $".{extension}").Strict();

    // --- [METADATA]

    internal static FileMetadata Stated(RasterMetadata image)
        => FileMetadata.Of(
            Text(image, ExifKey.Software),
            [(Text(image, ExifKey.DateTimeOriginal), Text(image, ExifKey.OffsetTimeOriginal).Bind(FileMetadata.Zoned)), (Text(image, ExifKey.DateTime), Text(image, s_offsetTime).Bind(FileMetadata.Zoned)), ((image.FormatDetails switch {
                DpxDetails { CreationTime: { Length: >= 19 } stamp } => Some($"{stamp[..10]} {stamp[11..19]}"),
                CineonDetails { CreationDate: { Length: >= 10 } day, CreationTime: { Length: >= 8 } hour } => Some($"{day[..10]} {hour[..8]}"),
                _ => Option<string>.None,
            }).Filter(static stamp => FileMetadata.Local(stamp).IsSome), None)],
            Tagged(image, ExifKey.XResolution).Bind(resolution => FileMetadata.DotsPerInch(resolution.AsDouble(),
                    Tagged(image, ExifKey.ResolutionUnit).Map(static unit => (int)unit.AsInteger()).IfNone((int)ResUnit.INCH)))
                || Optional(image.Resolution).Filter(static stated => stated.Unit is not ResolutionUnit.None).Map(static stated => stated.ToPerInch().X),
            toSeq(image.Text).Map(static text => (text.Key, text.Value)) + Text(image, ExifKey.ImageDescription).ToSeq().Bind(FileMetadata.Fielded) + Framed(image)) with {
            VerticalDensity = Tagged(image, ExifKey.YResolution).Bind(resolution => FileMetadata.DotsPerInch(resolution.AsDouble(),
                    Tagged(image, ExifKey.ResolutionUnit).Map(static unit => (int)unit.AsInteger()).IfNone((int)ResUnit.INCH)))
                || Optional(image.Resolution).Filter(static stated => stated.Unit is not ResolutionUnit.None).Map(static stated => stated.ToPerInch().Y),
            LensFocalLength = Tagged(image, ExifKey.FocalLength).Map(static entry => UnitsNet.Length.FromMillimeters(entry.AsDouble())),
            Aperture = Tagged(image, ExifKey.FNumber).Map(static entry => (float)entry.AsDouble()),
            FocalLengthIn35mmFilm = Tagged(image, ExifKey.FocalLengthIn35mmFilm).Map(static entry => (ushort)entry.AsInteger()),
            Peak = Nits(image.Hdr?.MaxContentLightLevel),
            Average = Nits(image.Hdr?.MaxFrameAverageLightLevel),
            Mastered = from peak in Nits(image.Hdr?.MasteringMaxLuminance)
                       from shown in Optional(image.Hdr?.MasteringPrimaries)
                       from gamut in Gamut.Of(Seq(shown.Red, shown.Green, shown.Blue, shown.White).Bind(static point => Seq(point.X, point.Y))).ToOption()
                       select new Color.Views.DisplayDevice(EncodingOf(image).ToOption().Flatten().IfNone(ColorEncoding.Srgb), peak, gamut) {
                           Black = UnitsNet.Luminance.FromNits(image.Hdr?.MasteringMinLuminance ?? 0d),
                       },
        };

    private static Option<ExifEntry> Tagged(RasterMetadata image, ExifKey key)
        => Optional(image.Exif).Bind(exif => exif.TryGet(key, out ExifEntry? entry) ? Some(entry) : None);

    private static Option<string> Text(RasterMetadata image, ExifKey key) => Tagged(image, key).Map(static entry => entry.AsString());

    private static Seq<(string Key, string Value)> Framed(RasterMetadata image) {
        Seq<(string Key, Option<string> Value)> stated = image.FormatDetails switch {
            DpxDetails film => [
                (nameof(film.Timecode), Optional(film.Timecode)), (nameof(film.FrameId), film.FrameId), (nameof(film.SlateInfo), film.SlateInfo), (nameof(film.Project), film.Project),
                (nameof(film.Creator), film.Creator), (nameof(film.Copyright), film.Copyright), (nameof(film.InputDevice), film.InputDevice), (nameof(film.FilmFormat), film.FilmFormat),
            ],
            CineonDetails film => [
                (nameof(film.FrameId), film.FrameId), (nameof(film.SlateInfo), film.SlateInfo), (nameof(film.Label), film.Label),
                (nameof(film.InputDevice), film.InputDevice), (nameof(film.FilmFormat), film.FilmFormat),
            ],
            _ => [],
        };
        return stated.Choose(static row => row.Value.Map(static text => text.ReplaceLineEndings(" ").Trim()).Filter(static text => text.Length > 0).Map(text => (row.Key, text)));
    }

    private static Option<UnitsNet.Luminance> Nits(double? level) => Optional(level).Filter(static nits => nits > 0d).Map(static nits => UnitsNet.Luminance.FromNits(nits));

    private static Option<HdrMetadata> Levels(FileMetadata metadata)
        => Some(new HdrMetadata {
            MaxContentLightLevel = (metadata.Peak | metadata.Average.Map(static _ => UnitsNet.Luminance.Zero)).Map(static level => level.Nits.ToDouble()).ToNullable(),
            MaxFrameAverageLightLevel = metadata.Average.Map(static level => level.Nits.ToDouble()).ToNullable(),
            MasteringPrimaries = metadata.Mastered.Map(static display => Primaries(display.LimitingGamut)).ValueUnsafe(),
            MasteringMaxLuminance = metadata.Mastered.Map(static display => display.Peak.Nits.ToDouble()).ToNullable(),
            MasteringMinLuminance = metadata.Mastered.Map(static display => display.Black.Nits.ToDouble()).ToNullable(),
        }).Filter(_ => (metadata.Facts & ImageFormat.Levelled) is not ImageFacts.None);

    private static ColorPrimaries Primaries(Gamut gamut) {
        Seq<double> at = gamut.Coordinates;
        return new(new(at[0], at[1]), new(at[2], at[3]), new(at[4], at[5]), new(at[6], at[7]));
    }

    private static Fin<RasterMetadata> Described(RasterMetadata image, FileMetadata metadata, PixelContent content,
        Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> tag, bool texts = false)
        => (texts ? Fielded(metadata.Fields) : metadata.Description, content.Encoding.Traverse(encoding => tag(encoding, metadata.Created)).As()).Apply((description, profile) => {
            ExifData exif = new();
            metadata.Software.Iter(software => exif.Set(ExifKey.Software, software));
            description.Iter(text => exif.Set(ExifKey.ImageDescription, text));
            metadata.Stamp.Iter(stamp => {
                exif.Set(ExifKey.DateTime, stamp);
                exif.Set(ExifKey.DateTimeOriginal, stamp);
            });
            metadata.Zone.Iter(zone => exif.Set(ExifKey.OffsetTimeOriginal, zone));
            metadata.FocalLengthIn35mmFilm.Iter(length => exif.Set(ExifKey.FocalLengthIn35mmFilm, length));
            metadata.LensFocalLength.Iter(length => exif.Set(ExifKey.FocalLength, Fraction((double)length.Millimeters)));
            metadata.Aperture.Iter(aperture => exif.Set(ExifKey.FNumber, Fraction(aperture)));
            metadata.Density.Iter(density => exif.Set(ExifKey.XResolution, Fraction(density)));
            metadata.VerticalDensity.Iter(density => exif.Set(ExifKey.YResolution, Fraction(density)));
            metadata.VerticalDensity.Iter(_ => exif.Set(ExifKey.ResolutionUnit, (ushort)ResUnit.INCH));
            exif.Set(ExifKey.ColorSpace, content.Encoding == Some(ColorEncoding.Srgb) ? (ushort)1 : ushort.MaxValue);
            (image.Exif, image.Resolution) = (exif, metadata.Density.Map(density => new Resolution(density, metadata.VerticalDensity.IfNone(density), ResolutionUnit.PerInch)).ToNullable());
            profile.Flatten().Iter(icc => image.IccProfile = icc.ToByteArray());
            metadata.Fields.ToSeq().Filter(_ => texts).Iter(field => image.Text.Add(new TextEntry(field.Key, field.Value)));
            return image;
        }).As();

    private static Fin<Option<string>> Fielded(Map<string, string> fields)
        => fields.ToSeq().Find(static field => field.Key.Length is < 1 or > 79
                || field.Key[0] is ' ' || field.Key[^1] is ' ' || field.Key.Contains("  ", StringComparison.Ordinal)
                || field.Key.AsSpan().ContainsAnyExceptInRange(' ', '\u00ff') || field.Key.AsSpan().ContainsAnyInRange('\u007f', '\u00a0')
                || field.Value.AsSpan().Contains('\0') || (field.Value.AsSpan().ContainsAnyInRange('\ud800', '\udfff')
                    && Try.lift(() => s_strictUtf8.GetByteCount(field.Value)).Run().IsFail))
            .Match<Fin<Option<string>>>(Some: static field => Fault.Of(ImagingReason.Malformed, field.Key), None: static () => Option<string>.None);

    // --- [READING]

    private static ExifFraction Fraction(double value) {
        SixLabors.ImageSharp.Rational fraction = new(value);
        return new(fraction.Numerator, fraction.Denominator);
    }

    internal static IO<OpenedImage> Image(ImageBytes bytes, string path, Option<AlphaConvention> declared = default, ReaderOptions? stated = null, int page = 0, bool orient = true)
        => Opened(bytes, path, s_context, declared, stated ?? s_basis, page, orient);

    internal static IO<OpenedImage> Developed(ImageBytes bytes, string path, Option<RawReaderOptions> development = default, bool orient = true, int page = 0)
        => Opened(bytes, path, s_cameras, None, development.IfNone(static () => new RawReaderOptions { ConvertColorTo = ColorProfile.DisplayP3, DefaultToneCurve = true }), page, orient);

    private static IO<OpenedImage> Opened(ImageBytes bytes, string path, EgamiContext context, Option<AlphaConvention> declared, ReaderOptions basis, int page, bool orient)
        => from metadata in IO.lift(() => bytes.Read(stream => Raster.ReadMetadata(stream, context, basis)))
           from info in IO.lift(() => bytes.Read(stream => Raster.Probe(stream, context, basis with { Hdr = new HdrDecode() })))
           let count = Optional(info.FrameCount).Match(Some: IO.pure, None: () => use(() => bytes.Read(stream => Raster.Load(stream, context, basis))).Map(static raster => raster.FrameCount).Bracket())
           from found in page is 0 ? unitIO : count.Bind(total => IO.lift(Fault.Unless(page >= 0 && page < total, ImagingReason.NoSamples, page)))
           let source = new Source(bytes, path, context, metadata, orient ? info : info with { Orientation = ImageOrientation.Normal }, declared,
               page is 0 ? basis : basis with { Frames = page..(page + 1) })
           let expands = info.Layout == RgbaF16.Layout || metadata.GainMap is not null
           let layered = metadata.FormatDetails is PsdDetails { Layers.Count: > 0 } details ? Some(details) : None
           select OpenedImage.Of(Stated(metadata), reading => page > 0 || (expands && !reading.Values) ? Expanded(source, reading, expands) : Pixels(source, reading), layered.Map(held => Layered(source, held))) with {
               Pages = count,
               Layers = IO.pure(layered.ToSeq().Bind(static held => toSeq(held.Layers)).Filter(static layer => layer.Kind is not PsdLayerKind.GroupEnd).Map(static layer => layer.Name).Strict()),
               Standard = Some(Pixels(source, new ImageReading())).Filter(_ => expands),
               GainMap = expands ? Gains(source) : IO.pure(Option<EmbeddedGainMap>.None),
           };

    private static IO<PixelReader> Pixels(Source source, ImageReading reading)
        => from stated in IO.lift(reading.Values ? Option<ColorEncoding>.None : EncodingOf(source))
           from extent in IO.lift(PixelExtent.Validated(source.Info.Width, source.Info.Height))
           let converts = !reading.Values && stated.IsNone
           let basis = reading.Values && source.Basis is DpxReaderOptions film ? film with { Linearize = false } : source.Basis
           let options = basis with {
               Recovery = converts && !reading.Partial ? RecoveryMode.Strict : RecoveryMode.Lenient,
               ConvertColorTo = converts ? ColorProfile.Srgb : basis.ConvertColorTo,
           }
           from stream in use(source.Bytes.Open)
           from rows in use(() => new Rows(stream, source.Context, options))
           from content in IO.pure<PixelContent>(reading.Values ? new PixelContent.Values()
               : Colored(source, rows.Layout, stated.IfNone(ColorEncoding.Srgb), source.Metadata))
           let limited = !reading.Values && source.Metadata.CodePoints is { FullRange: false, MatrixCoefficients: 0 } ? Some(Expanding.Of(rows.Layout.BitsPerChannel)) : None
           select PixelReader.Decoded(extent, content, source.Path, reading.Partial, (region, canvas, token) => rows.Read(region, canvas, limited, token))
               .Turned((int)source.Info.Orientation);

    private static IO<PixelReader> Expanded(Source source, ImageReading reading, bool expands)
        => (from raster in use(() => source.Bytes.Read(stream => Raster.Load(stream, source.Context, expands && !reading.Values ? source.Basis with { Hdr = new HdrDecode() } : source.Basis)))
            from encoding in IO.lift(reading.Values ? Option<ColorEncoding>.None : EncodingOf(raster.Metadata))
            from frame in Frame(raster, reading.Values ? new PixelContent.Values() : Colored(source, raster.Layout, encoding.IfNone(expands ? ColorEncoding.LinearSrgb : ColorEncoding.Srgb), raster.Metadata))
            from judged in IO.lift(frame.Checked(source.Path, reading.Partial, Noted(raster.Metadata, source.Metadata.Warnings.Count, frame.Window)))
            select (PixelReader)judged.Turned((int)source.Info.Orientation)).Bracket();

    private static IO<PixelFrame> Frame(Raster raster, PixelContent content)
        => IO.lift(PixelExtent.Validated(raster.Width, raster.Height)).Map(extent => new PixelFrame(default, extent, extent, content,
            pixels => raster.CopyToTensor(pixels, new() { Layout = TensorLayout.Hwc, Channels = TensorChannels.Rgba })));

    private static IO<Option<EmbeddedGainMap>> Gains(Source source) {
        IO<Option<GainMap>> held = source.Metadata.GainMap is { } known ? IO.pure(Some(known))
            : use(() => source.Bytes.Read(stream => Raster.Load(stream, source.Context, source.Basis with { Hdr = null, ReadMetadata = true })))
                .Map(static raster => Optional(raster.Metadata.GainMap)).Bracket();
        return held.Bind(found => found.Traverse(map =>
            (from samples in use(() => map.ToRaster(source.Context))
             from frame in Frame(samples, new PixelContent.Values())
             select new EmbeddedGainMap(frame.Turned((int)source.Info.Orientation), Settings(map), map.Info.UseBaseColorSpace,
                 Optional(map.Info.AlternateProfile).Bind(EncodingOf).Map(static encoding => encoding.Gamut))).Bracket()).As());
    }

    private static Color.Views.GainMap Settings(GainMap map) {
        GainMapInfo info = map.Info;
        float first = (float)double.Exp2(info.HdrCapacityMin);
        float second = (float)double.Exp2(info.HdrCapacityMax);
        bool reverse = info.BaseRenditionIsHdr && first < second;
        return new() {
            PerChannel = map.Channels is 3, ChannelMetadata = true,
            MinimumLogGain = Channels(info.GainMapMin), MaximumLogGain = Channels(info.GainMapMax), Gamma = Channels(info.Gamma),
            StandardOffset = Channels(info.OffsetSdr), AlternateOffset = Channels(info.OffsetHdr),
            StandardHeadroom = reverse ? second : first, AlternateHeadroom = reverse ? first : second,
        };

        static Vector3 Channels(GainMapValues values) => new((float)values.Red, (float)values.Green, (float)values.Blue);
    }

    private static PixelContent.Colors Colored(Source source, PixelLayoutInfo layout, ColorEncoding encoding, RasterMetadata metadata)
        => new(source.Declared.IfNone(layout.HasAlpha ? AlphaConvention.Straight : AlphaConvention.Opaque), encoding) {
            Headroom = encoding.Transfer switch {
                Transfer.Linear or Transfer.Pq or Transfer.Hlg => float.Max(1f, (float)((metadata.Hdr?.MaxContentLightLevel ?? 0d) / encoding.Transfer.Range.WhiteLuminance)),
                Transfer.Gamma or Transfer.Log => 1f,
            },
        };

    private static IEnumerable<PixelDamage> Noted(RasterMetadata metadata, int known, Rectangle area)
        => metadata.Warnings.Skip(known).Select(warning => new PixelDamage(area, Error.New(warning.Message)));

    private static Fin<Option<ColorEncoding>> EncodingOf(Source source) => source.Basis.ConvertColorTo is { } developed ? EncodingOf(developed) : EncodingOf(source.Metadata);

    private static Option<ColorEncoding> EncodingOf(ColorProfile profile)
        => profile.IsEquivalentTo(ColorProfile.Srgb) ? Some(ColorEncoding.Srgb) : ColorEncoding.Of(new IccProfile(profile.ToIcc()));

    private static Fin<Option<ColorEncoding>> EncodingOf(RasterMetadata metadata)
        => metadata switch {
            { CodePoints: { } stated } => ColorEncoding.Of(new CicpProfile(stated.Primaries, stated.TransferCharacteristics, matrixCoefficients: 0, fullRange: true)).Map(Some),
            { IccProfile.IsEmpty: false } => ColorEncoding.Of(new IccProfile(metadata.IccProfile.ToArray())),
            _ => EncodingOf(metadata.GetColorProfile()),
        };

    // --- [LAYERS]

    private static IO<Option<(OutputDepth Depth, Seq<DocumentLayer> Layers)>> Layered(Source source, PsdDetails details) {
        return from depth in IO.lift(PictureFile.Document.Depths.Find(held => held.Bits == details.BitsPerChannel).ToFin(Fault.Of(ImagingReason.Unsupported, details.BitsPerChannel)))
               from stated in IO.lift(details.ColorMode is PsdColorMode.Cmyk or PsdColorMode.Lab ? Some(ColorEncoding.Srgb) : EncodingOf(source))
               from encoding in IO.lift(stated.ToFin(Fault.Of(ImagingReason.Unsupported, details.ColorMode)))
               from canvas in IO.lift(PixelExtent.Validated(source.Info.Width, source.Info.Height))
               from layers in depth.Levels.IsNone ? Read<RgbaF32>(canvas, encoding) : Read<Rgba16>(canvas, encoding)
               select Some((Depth: depth, Layers: layers));

        IO<Seq<DocumentLayer>> Read<TPixel>(PixelExtent canvas, ColorEncoding encoding) where TPixel : unmanaged, IPixelType<TPixel>
            => (from stream in use(source.Bytes.Open)
                from document in use(() => PsdImage.ReadLayers<TPixel>(stream, source.Basis, source.Context))
                from layers in IO.lift(Stacked<TPixel>(document.Layers.ToLookup(static layer => layer.ParentIndex), -1, canvas, new PixelContent.Colors(AlphaConvention.Straight, Some(encoding))))
                select layers).Bracket();
    }

    private static Fin<Seq<DocumentLayer>> Stacked<TPixel>(ILookup<int, PsdLayerImage> layers, int parent, PixelExtent canvas, PixelContent content) where TPixel : unmanaged, IPixelType<TPixel> {
        return toSeq(layers[parent]).Traverse(Layer).As().Map(static made => made.Strict());

        Fin<DocumentLayer> Layer(PsdLayerImage layer)
            => from blend in Documents.Blend(layer.Info.Name, BinaryPrimitives.ReadUInt32BigEndian(Encoding.Latin1.GetBytes(layer.Info.BlendModeKey)))
               from held in layer.Info.Kind is PsdLayerKind.Layer
                   ? from mode in blend.ToFin(Fault.Of(ImagingReason.Unsupported, layer.Info.BlendModeKey))
                     from pixels in Kept(Optional(layer.Pixels as Raster<TPixel>), new(layer.X, layer.Y), canvas, content, static pixel => pixel.ToScaled())
                     select (DocumentLayer)new DocumentLayer.Raster(layer.Info.Name, pixels, mode, layer.Info.Opacity, layer.Info.IsVisible)
                   : Stacked<TPixel>(layers, layer.Index, canvas, content).Map<DocumentLayer>(children =>
                       new DocumentLayer.Folder(layer.Info.Name, blend, layer.Info.Opacity, layer.Info.IsVisible, layer.Info.Kind is PsdLayerKind.OpenGroup, children))
               from mask in Masked(layer, canvas)
               select held with { Fill = layer.Info.FillOpacity, Mask = mask, Clipped = layer.Info.IsClipped };
    }

    private static Fin<Option<PixelReader>> Masked(PsdLayerImage layer, PixelExtent canvas) {
        return Optional(layer.Mask).Filter(static mask => !mask.IsDisabled).Traverse(Read).As();

        Fin<PixelReader> Read(PsdMask mask) {
            Rectangle area = new(mask.Bounds.X, mask.Bounds.Y, mask.Bounds.Width, mask.Bounds.Height);
            using Raster<GrayF32> coverage = mask.Pixels.As<GrayF32>();
            return Kept(Some(coverage), area.Location, canvas, new PixelContent.Values(), static pixel => new Vector4(Vector3.Zero, pixel.L))
                .Map(painted => Documents.Masking(painted, area, mask.DefaultColor / (float)byte.MaxValue, mask.Density));
        }
    }

    private static Fin<PixelReader> Kept<TPixel>(Option<Raster<TPixel>> raster, System.Drawing.Point at, PixelExtent canvas, PixelContent content, Func<TPixel, Vector4> read) where TPixel : unmanaged, IPixelType<TPixel> {
        return from size in PixelExtent.Validated(int.Max(1, raster.Map(static held => held.Width).IfNone(0)), int.Max(1, raster.Map(static held => held.Height).IfNone(0)))
               from length in size.FrameLength
               let pixels = Copied(length)
               select PixelReader.Whole(canvas, new Rectangle(at.X, at.Y, size.Width, size.Height), content, IO.lift(() => new PixelFrame(at, size, canvas, content, i => read(pixels[i]))));

        TPixel[] Copied(int count) {
            TPixel[] held = new TPixel[count];
            raster.Iter(source => source.CopyPixelsTo(held));
            return held;
        }
    }

    // --- [WRITING]

    internal static Fin<Option<IccProfile>> Implied(ColorEncoding encoding, Option<DateTimeOffset> created) => encoding == ColorEncoding.Srgb ? Option<IccProfile>.None : Untagged(encoding);

    internal static Fin<Option<IccProfile>> Profiled(ColorEncoding encoding, Option<DateTimeOffset> created) => encoding.Icc(created).ToFin(Untagged(encoding)).Map(Some);

    internal static Fault<ImagingReason> Untagged(ColorEncoding encoding) => Fault.Of(ImagingReason.Unsupported, encoding);

    private static Fin<Option<IccProfile>> Coded(ColorEncoding encoding, Option<DateTimeOffset> created)
        => (encoding.Icc(created), encoding.Cicp) switch {
            ( { IsNone: true }, { IsNone: true }) => Untagged(encoding),
            var (icc, _) => icc,
        };

    private static Fin<Coder> Coding(ImageFormat format) => s_coders.TryGetValue(format, out Coder? coder) ? coder : Fault.Of(ImagingReason.Unsupported, format);

    internal static IO<Unit> Written(PictureFile.Raster file, FileMetadata metadata, Stream stream) {
        PixelReader pixels = file.Format.Lossy ? Curved(file.Pixels, file.Depth) : file.Pixels;
        return file.Format == ImageFormat.Jpeg ? Sampled(file with { Pixels = pixels }, metadata, stream)
            : IO.lift(Coding(file.Format)).Bind(coder => (file.Depth.Levels.IsNone, file.Depth == OutputDepth.UInt8, file.Alpha && file.Format.Holds.HasFlag(ImageFacts.Alpha)) switch {
                (true, _, _) => Typed<RgbF32>(coder),
                (_, true, false) => Typed<Rgb8>(coder),
                (_, true, true) => Typed<Rgba8>(coder),
                (_, false, false) => Typed<Rgb16>(coder),
                (_, false, true) => Typed<Rgba16>(coder),
            });

        IO<Unit> Typed<TPixel>(Coder coder) where TPixel : unmanaged, IPixelType<TPixel> {
            WriterOptions options = coder.Options(file);
            Option<double> white = pixels.Content.Encoding.Map(static encoding => encoding.Transfer)
                .Filter(transfer => file.Format.Holds.HasFlag(ImageFacts.LightLevels) && transfer is Transfer.Pq or Transfer.Hlg && (metadata.Peak.IsNone || metadata.Average.IsNone))
                .Map(static transfer => transfer.Range.WhiteLuminance);
            return options is HeicWriterOptions or AvifWriterOptions
                ? Held<TPixel>(pixels, image => Marked(image, coder), metadata, white).Bind(raster => IO.lift(environment => {
                    raster.Save(stream, coder.Format, options, progress: null, environment.Token);
                    return unit;
                })).Bracket()
                : IO.lift(() => Marked(new RasterMetadata(), coder)).Bind(Streamed);

            IO<Unit> Streamed(RasterMetadata described) {
                return (white.IsSome, stream is { CanRead: true, CanSeek: true }) switch {
                    (false, _) => Encoded(metadata, None).Map(static _ => unit),
                    (_, true) => from start in IO.lift(() => stream.Position)
                                 from levels in Encoded(metadata.Levelled(UnitsNet.Luminance.Zero, UnitsNet.Luminance.Zero), white)
                                 from restated in IO.lift(() => Levels(levels).Iter(held => Restated(stream, start, held)))
                                 select restated,
                    (_, false) => pixels.Metered(metadata, white, static (_, _) => unitIO).Bind(levels => Encoded(levels, None)).Map(static _ => unit),
                };

                IO<FileMetadata> Encoded(FileMetadata levels, Option<double> measure)
                    => (from stated in IO.lift(() => { described.Hdr = Levels(levels).ValueUnsafe(); })
                        from encoder in use(() => RasterEncoder.Create<TPixel>(stream, coder.Format, pixels.Extent.Width, pixels.Extent.Height, options, described, s_context))
                        from measured in pixels.Metered(metadata, measure, (band, frame) =>
                            (from raster in use(() => Raster.Create<TPixel>(pixels.Extent.Width, band.Bottom - band.Top, s_context))
                             from filled in Filled(raster, frame, band, band.Top)
                             from sent in IO.liftVAsync(environment => encoder.WriteRowsAsync(raster, raster.Height, environment.Token).ToUnit())
                             select sent).Bracket())
                        from completed in IO.liftVAsync(environment => encoder.CompleteAsync(environment.Token).ToUnit())
                        select measured).Bracket();
            }
        }

        Fin<RasterMetadata> Marked(RasterMetadata image, Coder coder) => file.Format == ImageFormat.Radiance ? image : Described(image, metadata, pixels.Content, coder.Tag, texts: file.Format == ImageFormat.Png).Map(described => {
            described.CodePoints = pixels.Content.Encoding.Bind(static encoding => encoding.Cicp).Map(static cicp =>
                new ColorCodePoints((byte)cicp.ColorPrimaries, (byte)cicp.TransferCharacteristics, (byte)cicp.MatrixCoefficients, cicp.FullRange)).ToNullable();
            return described;
        });
    }

    private static PixelReader Curved(PixelReader pixels, OutputDepth depth) {
        return pixels.Content.Encoding.Filter(static encoding => encoding.Transfer is Transfer.Linear).Map(static encoding => encoding.Gamut).Match(
            Some: gamut => depth == OutputDepth.UInt8 ? pixels.Converted(new ColorEncoding(gamut, Transfer.Gamma.Srgb)) : Bright(gamut, gamut.Cicp.IsSome ? gamut : Gamut.Rec2020),
            None: () => pixels);

        PixelReader Bright(Gamut working, Gamut stored) {
            (Matrix4x4 primaries, Func<Vector3, Vector3> signal) = (working.MatrixTo(stored), Transfer.Pq.High.Response(stored).Signal);
            PixelContent content = new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(stored, Transfer.Pq.High));
            return pixels with {
                Content = content,
                Integers = false,
                Read = region => pixels.Read(region).Map(frame => frame.Straight.Map(content, color => new Vector4(signal(Vector3.Transform(color.AsVector3(), primaries)), color.W))),
            };
        }
    }

    private static IO<Raster<TPixel>> Held<TPixel>(PixelReader pixels, Func<RasterMetadata, Fin<RasterMetadata>> tag, FileMetadata metadata, Option<double> white = default)
        where TPixel : unmanaged, IPixelType<TPixel>
        => from raster in use(() => Raster.Create<TPixel>(pixels.Extent.Width, pixels.Extent.Height, s_context))
           from described in IO.lift(tag(raster.Metadata))
           from measured in pixels.Metered(metadata, white, (band, frame) => Filled(raster, frame, band, 0))
           from stated in IO.lift(() => { described.Hdr = Levels(measured).ValueUnsafe(); })
           select raster;

    private static void Restated(Stream stream, long start, HdrMetadata levels) {
        const int Lead = 2 * sizeof(uint);
        const int Signature = 8;
        Span<byte> chunk = stackalloc byte[Lead + 3 * sizeof(uint)];
        long end = stream.Position;
        long at = start + Signature;
        while (at <= end - chunk.Length) {
            stream.Position = at;
            stream.ReadExactly(chunk[..Lead]);
            if (chunk[sizeof(uint)..Lead].SequenceEqual("IEND"u8)) break;
            if (chunk[sizeof(uint)..Lead].SequenceEqual("cLLI"u8) && BinaryPrimitives.ReadUInt32BigEndian(chunk) == 2 * sizeof(uint)) {
                BinaryPrimitives.WriteUInt32BigEndian(chunk[Lead..], Units(levels.MaxContentLightLevel));
                BinaryPrimitives.WriteUInt32BigEndian(chunk[(Lead + sizeof(uint))..], Units(levels.MaxFrameAverageLightLevel));
                BinaryPrimitives.WriteUInt32BigEndian(chunk[^sizeof(uint)..], Crc32.HashToUInt32(chunk[sizeof(uint)..^sizeof(uint)]));
                stream.Position = at;
                stream.Write(chunk);
                break;
            }

            at += Lead + BinaryPrimitives.ReadUInt32BigEndian(chunk) + sizeof(uint);
        }

        stream.Position = end;

        static uint Units(double? nits) => uint.CreateSaturating(double.Round((nits ?? 0d) * 10_000d, MidpointRounding.ToEven));
    }

    private static IO<Unit> Filled<TPixel>(Raster<TPixel> raster, PixelFrame frame, (int Top, int Bottom) band, int top) where TPixel : unmanaged, IPixelType<TPixel>
        => Filled(frame, band, TPixel.Layout.ChannelType, y => MemoryMarshal.AsBytes(raster.Row(y - top)));

    private static IO<Unit> Filled(PixelFrame frame, (int Top, int Bottom) band, PixelChannelType type, Func<int, Span<byte>> row) {
        return type switch {
            PixelChannelType.Float32 => RowsWritten(y => frame.Samples(y, MemoryMarshal.Cast<byte, float>(row(y)))),
            PixelChannelType.Unorm8 => Encoded(OutputDepth.UInt8),
            PixelChannelType.Unorm16 => Encoded(OutputDepth.UInt16),
            _ => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, type)),
        };

        IO<Unit> RowsWritten(Action<int> write) => IO.lift(environment => ignore(Parallel.For(band.Top, band.Bottom, new ParallelOptions { CancellationToken = environment.Token }, write)));

        IO<Unit> Encoded(OutputDepth depth) => RowsWritten(y => {
            Span<byte> target = row(y);
            using SpanOwner<float> samples = SpanOwner<float>.Allocate(target.Length / depth.SampleBytes);
            frame.Samples(y, samples.Span);
            depth.Encode(samples.Span, target);
        });
    }

    private static IO<Unit> Sampled(PictureFile.Raster file, FileMetadata metadata, Stream stream)
        => (from described in IO.lift(Described(new RasterMetadata(), metadata, file.Pixels.Content, (encoding, created) => file.Color.Tag(encoding, created)))
            from image in use(() => new SixLabors.ImageSharp.Image<Rgb24>(s_unlimited.Value, file.Pixels.Extent.Width, file.Pixels.Extent.Height))
            from stated in IO.lift(() => {
                image.Metadata.ExifProfile = new ExifProfile(described.Exif?.ToBytes().ToArray());
                image.Metadata.IccProfile = described.IccProfile.IsEmpty ? null : new IccProfile(described.IccProfile.ToArray());
                metadata.Density.Iter(density => (image.Metadata.HorizontalResolution, image.Metadata.VerticalResolution) = (density, metadata.VerticalDensity.IfNone(density)));
            })
            from filled in PixelReader.Bands(Seq(file.Pixels), 1, (_, band, frame) => Filled(frame, band, PixelChannelType.Unorm8, y => MemoryMarshal.AsBytes(image.DangerousGetPixelRowMemory(y).Span)))
            from saved in IO.liftAsync(environment => image.SaveAsync(stream, new SixLabors.ImageSharp.Formats.Jpeg.JpegEncoder { Quality = file.Quality, ColorType = file.Color.Type }, environment.Token).ToUnit())
            select saved).Bracket();

    // --- [GAIN_MAPS]

    internal static IO<Unit> Written(PictureFile.GainMap file, FileMetadata metadata, Stream stream)
        => (from coder in IO.lift(Fault.Unless(file.Container.Lossy, ImagingReason.Unsupported, file.Container).Bind(_ => Coding(file.Container)))
            from encoding in IO.lift(file.Pixels.Content.Encoding.ToFin(Fault.Of(ImagingReason.Unsupported, file.Pixels.Content)))
            let target = file.Target.IfNone(() => new ColorEncoding(encoding.Gamut, Transfer.Gamma.Srgb))
            from profile in IO.lift(target.Icc().ToFin(Untagged(target)))
            from light in Held(file.Pixels, ColorEncoding.Linear(encoding.Gamut), metadata)
            from standard in file.Standard.Match(
                Some: pixels => Held(pixels, target, metadata).Map(static Raster (shown) => shown),
                None: () => use(Raster (EnvIO environment) => light.Derive(
                    steps => steps.ToneMap().ConvertColor(ColorProfile.FromIcc(profile.ToByteArray())), environment.Token)))
            from written in IO.lift(environment => {
                standard.Metadata.GainMap = GainMap.Create(light, standard, new() { MultiChannel = file.Container != ImageFormat.Heic || !light.IsGray() || !standard.IsGray() });
                standard.Save(stream, coder.Format, coder.Options(new(file.Pixels, file.Container, OutputDepth.UInt8) { Quality = file.Quality }), progress: null, environment.Token);
                return unit;
            })
            select written).Bracket();

    private static IO<Raster<RgbaF32>> Held(PixelReader pixels, ColorEncoding encoding, FileMetadata metadata)
        => Held<RgbaF32>(pixels.Converted(encoding), image =>
            Described(image, metadata, pixels.Content.Encoded(encoding), static (held, created) => held.Transfer is Transfer.Linear ? Option<IccProfile>.None : Profiled(held, created))
                .Map(described => {
                    described.ColorSpace = encoding.Transfer is Transfer.Linear ? ColorSpaceHint.Linear : ColorSpaceHint.Unknown;
                    described.Primaries = Primaries(encoding.Gamut);
                    return described;
                }), FileMetadata.Empty);
}
