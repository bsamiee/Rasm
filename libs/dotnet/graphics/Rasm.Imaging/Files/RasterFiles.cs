using System.Buffers.Binary;
using System.Collections.Generic;
using System.ComponentModel;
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
using Wacton.Unicolour;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RasterFiles {
    private const int RowsAtOnce = 64;
    private static readonly UTF8Encoding s_strictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);
    private static readonly ExifKey s_offsetTime = new((ushort)ExifTag.OffsetTime, ExifIfd.Exif);
    private static readonly ExifKey s_focalLength = new((ushort)ExifTag.FocalLengthIn35mmFilm, ExifIfd.Exif);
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
    [Description("How a file is read unless a caller states more. A film scan gives the light it recorded")]
    private static readonly DpxReaderOptions s_basis = new() { Linearize = true };
    private static readonly Lazy<SixLabors.ImageSharp.Configuration> s_unlimited = new(static () => {
        SixLabors.ImageSharp.Configuration configuration = SixLabors.ImageSharp.Configuration.Default.Clone();
        configuration.MemoryAllocator = MemoryAllocator.Create(new MemoryAllocatorOptions { AllocationLimitMegabytes = 1 << 20 });
        return configuration;
    });

    [Description("How a format is written: its coder, the options a file sets on it, and the color it can state. A coder takes rows as they come, or every pixel at once")]
    private sealed record Coder(FormatInfo Format, Func<PictureFile.Raster, bool, WriterOptions> Options, Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> Tag) {
        public bool Whole { get; init; }
    }

    private static readonly FrozenDictionary<ImageFormat, Coder> s_coders = new Dictionary<ImageFormat, Coder> {
        [ImageFormat.Png] = new(PngFormat.Info, static (_, _) => new PngWriterOptions { ParallelCompression = true }, Coded),
        [ImageFormat.Jpeg] = new(Egami.Formats.Jpeg.JpegFormat.Info, static (file, _) => new JpegWriterOptions { Quality = file.Quality }, Profiled) { Whole = true },
        [ImageFormat.Heic] = new(HeicFormat.Info, static (file, _) => new HeicWriterOptions { Quality = file.Quality, BitDepth = file.Depth.Bits }, Coded) { Whole = true },
        [ImageFormat.Avif] = new(AvifFormat.Info, static (file, _) => new AvifWriterOptions { Quality = file.Quality, BitDepth = file.Depth.Bits }, Coded) { Whole = true },
        [ImageFormat.Radiance] = new(RadianceFormat.Info, static (_, _) => RadianceWriterOptions.Default, static (_, _) => Option<IccProfile>.None),
        [ImageFormat.Bmp] = new(BmpFormat.Info, static (_, alpha) => new BmpWriterOptions { PixelFormat = alpha ? BmpPixelFormat.Bgra32 : BmpPixelFormat.Bgr24 }, Profiled),
        [ImageFormat.Targa] = new(TgaFormat.Info, static (file, alpha) => new TgaWriterOptions { Rle = file.RunLength, PixelFormat = alpha ? TgaPixelFormat.Bgra32 : TgaPixelFormat.Bgr24 }, Implied),
    }.ToFrozenDictionary();

    internal static Seq<string> Extensions { get; } = toSeq(s_cameras.Formats)
        .Filter(static format => format.Reader is not null).Bind(static format => toSeq(format.Extensions)).Map(static extension => $".{extension}").Strict();

    // --- [METADATA]

    internal static FileMetadata Stated(RasterMetadata image)
        => FileMetadata.Of(
            Text(image, ExifKey.Software),
            [(Text(image, ExifKey.DateTimeOriginal), Text(image, ExifKey.OffsetTimeOriginal).Bind(FileMetadata.Zoned)), (Text(image, ExifKey.DateTime), Text(image, s_offsetTime).Bind(FileMetadata.Zoned)), (Scanned(image), None)],
            Tagged(image, ExifKey.XResolution).Bind(resolution => FileMetadata.DotsPerInch(resolution.AsDouble(),
                    Tagged(image, ExifKey.ResolutionUnit).Map(static unit => (int)unit.AsInteger()).IfNone((int)ResUnit.INCH)))
                || Optional(image.Resolution).Filter(static stated => stated.Unit is not ResolutionUnit.None).Map(static stated => stated.ToPerInch().X),
            toSeq(image.Text).Map(static text => (text.Key, text.Value)) + Text(image, ExifKey.ImageDescription).ToSeq().Bind(FileMetadata.Fielded) + Framed(image)) with {
            FocalLengthIn35mmFilm = Tagged(image, s_focalLength).Map(static entry => (ushort)entry.AsInteger()),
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

    [Description("When a film frame was scanned, as its header states it")]
    private static Option<string> Scanned(RasterMetadata image)
        => (image.FormatDetails switch {
            DpxDetails { CreationTime: { Length: >= 19 } stamp } => Some($"{stamp[..10]} {stamp[11..19]}"),
            CineonDetails { CreationDate: { Length: >= 10 } day, CreationTime: { Length: >= 8 } hour } => Some($"{day[..10]} {hour[..8]}"),
            _ => Option<string>.None,
        }).Filter(static stamp => FileMetadata.Local(stamp).IsSome);

    [Description("What the header of a film scan tells of its frame, each under its own name")]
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

    [Description("A level of a file, where 0 stands for one that is not known")]
    private static Option<UnitsNet.Luminance> Nits(double? level) => Optional(level).Filter(static nits => nits > 0d).Map(static nits => UnitsNet.Luminance.FromNits(nits));

    [Description("Levels and display as a file holds them, none where neither is stated")]
    internal static Option<HdrMetadata> Levels(FileMetadata metadata)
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

    [Description("Writes what stands beside the pixels of a raster or a file. A file with texts of its own keeps its fields there, apart from the EXIF description")]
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
            metadata.Density.Map(static density => new SixLabors.ImageSharp.Rational(density)).Iter(density => {
                exif.Set(ExifKey.XResolution, new ExifFraction(density.Numerator, density.Denominator));
                exif.Set(ExifKey.YResolution, new ExifFraction(density.Numerator, density.Denominator));
                exif.Set(ExifKey.ResolutionUnit, (ushort)ResUnit.INCH);
            });
            exif.Set(ExifKey.ColorSpace, content.Encoding == Some(ColorEncoding.Srgb) ? (ushort)1 : ushort.MaxValue);
            (image.Exif, image.Resolution) = (exif, metadata.Density.Map(static density => new Resolution(density, density, ResolutionUnit.PerInch)).ToNullable());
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

    private sealed record Source(ImageBytes Bytes, string Path, EgamiContext Context, RasterMetadata Metadata, RasterInfo Info, Option<AlphaConvention> Declared, ReaderOptions Basis);

    internal static IO<OpenedImage> Image(ImageBytes bytes, string path, Option<AlphaConvention> declared = default, ReaderOptions? stated = null)
        => Opened(bytes, path, s_context, declared, stated ?? s_basis);

    [Description("A picture developed from what a camera recorded, with the white balance, color and lens corrections its file states, on a system that develops none itself")]
    internal static IO<OpenedImage> Developed(ImageBytes bytes, string path)
        => Opened(bytes, path, s_cameras, None, new RawReaderOptions { ConvertColorTo = ColorProfile.DisplayP3, DefaultToneCurve = true });

    private static IO<OpenedImage> Opened(ImageBytes bytes, string path, EgamiContext context, Option<AlphaConvention> declared, ReaderOptions basis)
        => from metadata in IO.lift(() => Raster.ReadMetadata(PictureFile.Reader(bytes), context, basis))
           from info in IO.lift(() => Raster.Probe(PictureFile.Reader(bytes), context, basis with { Hdr = new HdrDecode() }))
           let source = new Source(bytes, path, context, metadata, info, declared, basis)
           let expands = info.Layout == RgbaF16.Layout || metadata.GainMap is not null
           let layered = metadata.FormatDetails is PsdDetails { Layers.Count: > 0 } details ? Some(details) : None
           select OpenedImage.Of(Stated(metadata), reading => expands && !reading.Values ? Expanded(source, reading) : Pixels(source, reading), layered.Map(held => Layered(source, held))) with {
               Layers = IO.pure(layered.ToSeq().Bind(static held => toSeq(held.Layers)).Filter(static layer => layer.Kind is not PsdLayerKind.GroupEnd).Map(static layer => layer.Name).Strict()),
               Standard = Some(Pixels(source, new ImageReading())).Filter(_ => expands),
               GainMap = expands ? Gains(source) : IO.pure(Option<EmbeddedGainMap>.None),
           };

    private static IO<PixelReader> Pixels(Source source, ImageReading reading)
        => from stated in IO.lift(reading.Values ? Fin.Succ(Option<ColorEncoding>.None) : EncodingOf(source))
           from extent in IO.lift(PixelExtent.Validated(source.Info.Width, source.Info.Height))
           let converts = !reading.Values && stated.IsNone
           let basis = reading.Values && source.Basis is DpxReaderOptions film ? film with { Linearize = false } : source.Basis
           let options = basis with {
               Recovery = converts && !reading.Partial ? RecoveryMode.Strict : RecoveryMode.Lenient,
               ConvertColorTo = converts ? ColorProfile.Srgb : basis.ConvertColorTo,
           }
           let content = reading.Values ? new PixelContent.Values()
               : Colored(source.Declared.IfNone(source.Info.Layout.HasAlpha ? AlphaConvention.Straight : AlphaConvention.Opaque), stated.IfNone(ColorEncoding.Srgb), source.Metadata)
           let limited = !reading.Values && source.Metadata.CodePoints is { FullRange: false, MatrixCoefficients: 0 } ? Some(Expanding.Of(source.Info.Layout.BitsPerChannel)) : None
           from rows in use(() => new Rows(() => RasterDecoder.Open(PictureFile.Reader(source.Bytes), source.Context, options)))
           select PixelReader.Decoded(extent, content, source.Path, reading.Partial, (region, canvas, token) => {
               ImmutableArray<PixelDamage> damage = rows.Read(region, canvas, token);
               limited.Iter(kernel => Range(0, canvas.Height).Iter(y => canvas.Span.GetRowSpan(y).Into(canvas.Span.GetRowSpan(y), kernel)));
               return damage;
           }).Turned((int)source.Info.Orientation);

    private static IO<PixelReader> Expanded(Source source, ImageReading reading)
        => (from raster in use(() => Raster.Load<RgbaF32>(PictureFile.Reader(source.Bytes), s_context, new ReaderOptions { Hdr = new HdrDecode() }))
            from encoding in IO.lift(EncodingOf(raster.Metadata))
            from frame in Frame(raster, Colored(AlphaConvention.Opaque, encoding.IfNone(ColorEncoding.LinearSrgb), raster.Metadata))
            from judged in IO.lift(frame.Checked(source.Path, reading.Partial, Noted(raster.Metadata, source.Metadata.Warnings.Count, frame.Window)))
            select (PixelReader)judged.Turned((int)source.Info.Orientation)).Bracket();

    private static IO<PixelFrame> Frame(Raster<RgbaF32> raster, PixelContent content)
        => IO.lift(PixelExtent.Validated(raster.Width, raster.Height)).Bind(extent => PixelFrame.Filled(extent, content, canvas => IO.lift(() =>
            Range(0, canvas.Height).Iter(y => MemoryMarshal.Cast<RgbaF32, Vector4>(raster.Row(y)).CopyTo(canvas.Span.GetRowSpan(y))))));

    private static IO<Option<EmbeddedGainMap>> Gains(Source source) {
        IO<Option<GainMap>> held = source.Metadata.GainMap is { } known ? IO.pure(Some(known))
            : use(() => Raster.Load(PictureFile.Reader(source.Bytes), source.Context, source.Basis with { Hdr = null, ReadMetadata = true }))
                .Map(static raster => Optional(raster.Metadata.GainMap)).Bracket();
        return held.Bind(found => found.Traverse(map =>
            (from samples in use(() => map.ToRaster(source.Context))
             from values in use(samples.As<RgbaF32>)
             from frame in Frame(values, new PixelContent.Values())
             select new EmbeddedGainMap(frame.Turned((int)source.Info.Orientation), Settings(map), map.Info.UseBaseColorSpace,
                 Optional(map.Info.AlternateProfile).Bind(EncodingOf).Map(static encoding => encoding.Gamut))).Bracket()).As());
    }

    private static Color.Views.GainMap Settings(GainMap map) {
        GainMapInfo info = map.Info;
        float low = (float)double.Exp2(double.Min(info.HdrCapacityMin, info.HdrCapacityMax));
        float high = (float)double.Exp2(double.Max(info.HdrCapacityMin, info.HdrCapacityMax));
        return new() {
            PerChannel = map.Channels is 3, ChannelMetadata = true,
            MinimumLogGain = Channels(info.GainMapMin), MaximumLogGain = Channels(info.GainMapMax), Gamma = Channels(info.Gamma),
            StandardOffset = Channels(info.OffsetSdr), AlternateOffset = Channels(info.OffsetHdr),
            StandardHeadroom = info.BaseRenditionIsHdr ? high : low, AlternateHeadroom = info.BaseRenditionIsHdr ? low : high,
        };

        static Vector3 Channels(GainMapValues values) => new((float)values.Red, (float)values.Green, (float)values.Blue);
    }

    [Description("Colors of a file, with the peak it states as their headroom where its encoding reaches past white")]
    private static PixelContent Colored(AlphaConvention alpha, ColorEncoding encoding, RasterMetadata metadata)
        => new PixelContent.Colors(alpha, encoding) {
            Headroom = encoding.Transfer switch {
                Transfer.Linear or Transfer.Pq or Transfer.Hlg => float.Max(1f, (float)((metadata.Hdr?.MaxContentLightLevel ?? 0d) / DynamicRange.High.WhiteLuminance)),
                Transfer.Gamma or Transfer.Log => 1f,
            },
        };

    private static IEnumerable<PixelDamage> Noted(RasterMetadata metadata, int known, Rectangle area)
        => metadata.Warnings.Skip(known).Select(warning => new PixelDamage(area, Error.New(warning.Message)));

    [Description("Color of a picture as it is read: that it is developed into, or the one its file states")]
    private static Fin<Option<ColorEncoding>> EncodingOf(Source source) => source.Basis.ConvertColorTo is { } developed ? EncodingOf(developed) : EncodingOf(source.Metadata);

    private static Option<ColorEncoding> EncodingOf(ColorProfile profile)
        => profile.IsEquivalentTo(ColorProfile.Srgb) ? Some(ColorEncoding.Srgb) : ColorEncoding.Of(new IccProfile(profile.ToIcc()));

    private static Fin<Option<ColorEncoding>> EncodingOf(RasterMetadata metadata)
        => metadata switch {
            { CodePoints: { } stated } => ColorEncoding.Of(new CicpProfile(stated.Primaries, stated.TransferCharacteristics, matrixCoefficients: 0, fullRange: true)).Map(Some),
            { IccProfile.IsEmpty: false } => ColorEncoding.Of(new IccProfile(metadata.IccProfile.ToArray())),
            _ => EncodingOf(metadata.GetColorProfile()),
        };

    private readonly struct Expanding(Vector4 gain, Vector4 offset) : IKernel<Vector4, Vector4> {
        public static Expanding Of(int bits) => new(new Vector4(new Vector3((float.ScaleB(1f, bits) - 1f) / (219f * float.ScaleB(1f, bits - 8))), 1f), new Vector4(new Vector3(-16f / 219f), 0f));

        public Vector4 Invoke(Vector4 source) => source * gain + offset;
    }

    private sealed class Rows(Func<RasterDecoder> open) : IDisposable {
        private readonly Lock _gate = new();
        private RasterDecoder _decoder = open();
        private int _next;

        internal ImmutableArray<PixelDamage> Read(Rectangle region, Memory2D<Vector4> canvas, CancellationToken token) {
            lock (_gate) {
                if (region.Top < _next) {
                    _decoder.Dispose();
                    (_decoder, _next) = (open(), 0);
                }

                int noted = _decoder.Metadata.Warnings.Count;
                _next += _decoder.SkipRows(region.Top - _next);
                while (_next < region.Bottom) {
                    token.ThrowIfCancellationRequested();
                    using Raster<RgbaF32> band = Raster.Create<RgbaF32>(_decoder.Info.Width, int.Min(RowsAtOnce, region.Bottom - _next), s_context);
                    int read = _decoder.ReadRows(band);
                    for (int row = 0; row < band.Height; row++) {
                        Span<Vector4> line = canvas.Span.GetRowSpan(_next - region.Top + row);
                        if (row < read) MemoryMarshal.Cast<RgbaF32, Vector4>(band.Row(row)).Slice(region.Left, region.Width).CopyTo(line);
                        else line.Clear();
                    }

                    _next += band.Height;
                }

                return [.. Noted(_decoder.Metadata, noted, region)];
            }
        }

        public void Dispose() => _decoder.Dispose();
    }

    // --- [LAYERS]

    [Description("Layers of a PSD or a PSB with their pixels and masks. Those of inks and of Lab come in sRGB. Effects, adjustments, vector masks and soft edges of a mask show in the merged picture alone")]
    private static IO<Option<(OutputDepth Depth, Seq<DocumentLayer> Layers)>> Layered(Source source, PsdDetails details) {
        return from depth in IO.lift(PictureFile.Document.Depths.Find(held => held.Bits == details.BitsPerChannel).ToFin(Fault.Of(ImagingReason.Unsupported, details.BitsPerChannel)))
               from stated in IO.lift(details.ColorMode is PsdColorMode.Cmyk or PsdColorMode.Lab ? Fin.Succ(Some(ColorEncoding.Srgb)) : EncodingOf(source))
               from encoding in IO.lift(stated.ToFin(Fault.Of(ImagingReason.Unsupported, details.ColorMode)))
               from canvas in IO.lift(PixelExtent.Validated(source.Info.Width, source.Info.Height))
               from layers in depth.Levels.IsNone ? Read<RgbaF32>(canvas, encoding) : Read<Rgba16>(canvas, encoding)
               select Some((Depth: depth, Layers: layers));

        IO<Seq<DocumentLayer>> Read<TPixel>(PixelExtent canvas, ColorEncoding encoding) where TPixel : unmanaged, IPixelType<TPixel>
            => (from document in use(() => PsdImage.ReadLayers<TPixel>(PictureFile.Reader(source.Bytes), source.Basis, source.Context))
                from layers in IO.lift(() => Stacked<TPixel>(document.Layers.ToLookup(static layer => layer.ParentIndex), -1, canvas, new PixelContent.Colors(AlphaConvention.Straight, Some(encoding))))
                select layers).Bracket();
    }

    private static Fin<Seq<DocumentLayer>> Stacked<TPixel>(ILookup<int, PsdLayerImage> layers, int parent, PixelExtent canvas, PixelContent content) where TPixel : unmanaged, IPixelType<TPixel>
        => toSeq(layers[parent]).Traverse(layer => Documents.Blend(layer.Info.Name, BinaryPrimitives.ReadUInt32BigEndian(Encoding.Latin1.GetBytes(layer.Info.BlendModeKey)))
            .Bind(mode => layer.Info.Kind is PsdLayerKind.Layer ? Painted<TPixel>(layer, mode, canvas, content)
                : Gathered<TPixel>(layers, layer, mode, canvas, content))).As()
            .Map(static made => made.Strict());

    private static Fin<DocumentLayer> Gathered<TPixel>(ILookup<int, PsdLayerImage> layers, PsdLayerImage layer, Option<BlendingMode> blend, PixelExtent canvas, PixelContent content)
        where TPixel : unmanaged, IPixelType<TPixel>
        => from children in Stacked<TPixel>(layers, layer.Index, canvas, content)
           from mask in Masked(layer, canvas)
           select (DocumentLayer)new DocumentLayer.Folder(layer.Info.Name, blend, layer.Info.Opacity, layer.Info.IsVisible, layer.Info.Kind is PsdLayerKind.OpenGroup, children) {
               Fill = layer.Info.FillOpacity, Mask = mask, Clipped = layer.Info.IsClipped,
           };

    private static Fin<DocumentLayer> Painted<TPixel>(PsdLayerImage layer, Option<BlendingMode> blend, PixelExtent canvas, PixelContent content) where TPixel : unmanaged, IPixelType<TPixel>
        => from mode in blend.ToFin(Fault.Of(ImagingReason.Unsupported, layer.Info.BlendModeKey))
           from pixels in Kept(Optional(layer.Pixels as Raster<TPixel>), new(layer.X, layer.Y), canvas, content, static pixel => pixel.ToScaled())
           from mask in Masked(layer, canvas)
           select (DocumentLayer)new DocumentLayer.Raster(layer.Info.Name, pixels, mode, layer.Info.Opacity, layer.Info.IsVisible) {
               Fill = layer.Info.FillOpacity, Mask = mask, Clipped = layer.Info.IsClipped,
           };

    private static Fin<Option<PixelReader>> Masked(PsdLayerImage layer, PixelExtent canvas) {
        return Optional(layer.Mask).Filter(static mask => !mask.IsDisabled).Traverse(Read).As();

        Fin<PixelReader> Read(PsdMask mask) {
            Rectangle area = new(mask.Bounds.X, mask.Bounds.Y, mask.Bounds.Width, mask.Bounds.Height);
            using Raster<GrayF32> coverage = mask.Pixels.As<GrayF32>();
            return Kept(Some(coverage), area.Location, canvas, new PixelContent.Values(), static pixel => new Vector4(Vector3.Zero, pixel.L))
                .Map(painted => Documents.Masking(painted, area, mask.DefaultColor / (float)byte.MaxValue, mask.Density));
        }
    }

    [Description("Pixels of a raster that outlive it, on a canvas and turned into numbers at their first read. A layer without any is one clear pixel")]
    private static Fin<PixelReader> Kept<TPixel>(Option<Raster<TPixel>> raster, System.Drawing.Point at, PixelExtent canvas, PixelContent content, Func<TPixel, Vector4> read) where TPixel : unmanaged, IPixelType<TPixel> {
        return from size in PixelExtent.Validated(int.Max(1, raster.Map(static held => held.Width).IfNone(0)), int.Max(1, raster.Map(static held => held.Height).IfNone(0)))
               from bounded in Fault.Unless((long)size.Width * size.Height <= PixelExtent.MaximumPixels, ImagingReason.Oversize, (size.Width, size.Height))
               let pixels = Copied(size)
               select PixelReader.Whole(canvas, new Rectangle(at.X, at.Y, size.Width, size.Height), content, IO.lift(() => new PixelFrame(at, size, canvas, content, Taken(pixels, size))));

        TPixel[] Copied(PixelExtent size) {
            TPixel[] held = new TPixel[size.Width * size.Height];
            raster.Iter(source => Range(0, source.Height).Iter(y => source.Row(y).CopyTo(held.AsSpan(y * size.Width, size.Width))));
            return held;
        }

        Vector4[] Taken(TPixel[] held, PixelExtent size) {
            Vector4[] taken = GC.AllocateUninitializedArray<Vector4>(held.Length);
            _ = Parallel.For(0, size.Height, y => {
                for (int at = y * size.Width; at < (y + 1) * size.Width; at++) taken[at] = read(held[at]);
            });
            return taken;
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
                (true, _, _) => Typed<RgbF32>(coder, OutputDepth.Float32, alpha: false),
                (_, true, false) => Typed<Rgb8>(coder, OutputDepth.UInt8, alpha: false),
                (_, true, true) => Typed<Rgba8>(coder, OutputDepth.UInt8, alpha: true),
                (_, false, false) => Typed<Rgb16>(coder, OutputDepth.UInt16, alpha: false),
                (_, false, true) => Typed<Rgba16>(coder, OutputDepth.UInt16, alpha: true),
            });

        IO<Unit> Typed<TPixel>(Coder coder, OutputDepth depth, bool alpha) where TPixel : unmanaged, IPixelType<TPixel>
            => coder.Whole ? Whole<TPixel>(pixels, depth, coder.Format, coder.Options(file, alpha), image => Marked(image, coder), metadata, stream)
                : IO.lift(Marked(new RasterMetadata(), coder)).Bind(described => Streamed<TPixel>(pixels, depth, coder.Format, coder.Options(file, alpha), described, metadata, stream));

        Fin<RasterMetadata> Marked(RasterMetadata image, Coder coder) => Described(image, metadata, pixels.Content, coder.Tag, texts: file.Format == ImageFormat.Png).Map(described => {
            described.CodePoints = pixels.Content.Encoding.Bind(static encoding => encoding.Cicp).Map(static cicp =>
                new ColorCodePoints((byte)cicp.ColorPrimaries, (byte)cicp.TransferCharacteristics, (byte)cicp.MatrixCoefficients, cicp.FullRange)).ToNullable();
            return described;
        });
    }

    [Description("Light as a lossy file stores it, as even steps of light band: by the sRGB curve in 8 bits, and by PQ in more, where 1 shows at the white BT.2408 states")]
    private static PixelReader Curved(PixelReader pixels, OutputDepth depth) {
        return pixels.Content.Encoding.Filter(static encoding => encoding.Transfer is Transfer.Linear).Map(static encoding => encoding.Gamut).Match(
            Some: gamut => depth == OutputDepth.UInt8 ? pixels.Converted(new ColorEncoding(gamut, Transfer.Gamma.Srgb)) : Bright(gamut, gamut.Cicp.IsSome ? gamut : Gamut.Rec2020),
            None: () => pixels);

        PixelReader Bright(Gamut working, Gamut stored) {
            (Matrix4x4 primaries, Func<Vector3, Vector3> signal) = (working.MatrixTo(stored), Transfer.Pq.High.Response(stored).Signal);
            PixelContent content = new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(stored, Transfer.Pq.High));
            return pixels with {
                Content = content,
                Read = region => pixels.Read(region).Map(frame => frame.Straight.Map(content, color => new Vector4(signal(Vector3.Transform(color.AsVector3(), primaries)), color.W))),
            };
        }
    }

    [Description("A file its format writes only from every pixel at once")]
    private static IO<Unit> Whole<TPixel>(PixelReader pixels, OutputDepth depth, FormatInfo format, WriterOptions options, Func<RasterMetadata, Fin<RasterMetadata>> tag,
        FileMetadata metadata, Stream stream) where TPixel : unmanaged, IPixelType<TPixel> {
        (PixelReader metered, IO<FileMetadata> levelled) = pixels.Metered(metadata);
        return (from raster in use(() => Raster.Create<TPixel>(pixels.Extent.Width, pixels.Extent.Height, s_context))
                from described in IO.lift(tag(raster.Metadata))
                from filled in PixelReader.Bands(Seq(metered), 1, (_, band, frame) => Filled(raster, frame, band, 0, depth))
                from levels in levelled
                from saved in IO.lift(environment => {
                    described.Hdr = Levels(levels).ValueUnsafe();
                    raster.Save(stream, format, options, progress: null, environment.Token);
                    return unit;
                })
                select saved).Bracket();
    }

    [Description("A file written as its rows are read. Light levels stand before the rows in a PNG, so they are put there at the end, or from a first reading where the stream cannot go back")]
    private static IO<Unit> Streamed<TPixel>(PixelReader pixels, OutputDepth depth, FormatInfo format, WriterOptions options, RasterMetadata described,
        FileMetadata metadata, Stream stream) where TPixel : unmanaged, IPixelType<TPixel> {
        (PixelReader metered, IO<FileMetadata> levelled) = pixels.Metered(metadata);
        return (ReferenceEquals(metered, pixels), stream is { CanRead: true, CanSeek: true }) switch {
            (true, _) => Encoded(pixels, metadata),
            (_, true) => from start in IO.lift(() => stream.Position)
                         from encoded in Encoded(metered, metadata.Levelled(UnitsNet.Luminance.Zero, UnitsNet.Luminance.Zero))
                         from levels in levelled
                         from restated in IO.lift(() => Levels(levels).Iter(held => Restated(stream, start, held)))
                         select restated,
            (_, false) => from read in PixelReader.Bands(Seq(metered), 1, static (_, _, _) => unitIO)
                          from levels in levelled
                          from encoded in Encoded(pixels, levels)
                          select encoded,
        };

        IO<Unit> Encoded(PixelReader source, FileMetadata levels)
            => (from stated in IO.lift(() => { described.Hdr = Levels(levels).ValueUnsafe(); })
                from encoder in use(() => RasterEncoder.Create<TPixel>(stream, format, source.Extent.Width, source.Extent.Height, options, described, s_context))
                from rows in PixelReader.Bands(Seq(source), 1, (_, band, frame) =>
                    (from raster in use(() => Raster.Create<TPixel>(source.Extent.Width, band.Bottom - band.Top, s_context))
                     from filled in Filled(raster, frame, band, band.Top, depth)
                     from sent in IO.liftVAsync(environment => encoder.WriteRowsAsync(raster, raster.Height, environment.Token).ToUnit())
                     select sent).Bracket())
                from completed in IO.liftVAsync(environment => encoder.CompleteAsync(environment.Token).ToUnit())
                select completed).Bracket();
    }

    [Description("Puts light levels into the chunk of a PNG that already stands for them")]
    private static void Restated(Stream stream, long start, HdrMetadata levels) {
        const int Lead = 2 * sizeof(uint);
        const int Signature = 8;
        Span<byte> chunk = stackalloc byte[Lead + (3 * sizeof(uint))];
        long end = stream.Position;
        long at = start + Signature;
        while (true) {
            stream.Position = at;
            stream.ReadExactly(chunk[..Lead]);
            if (chunk[sizeof(uint)..Lead].SequenceEqual("cLLI"u8)) break;
            at += Lead + BinaryPrimitives.ReadUInt32BigEndian(chunk) + sizeof(uint);
        }

        BinaryPrimitives.WriteUInt32BigEndian(chunk[Lead..], Units(levels.MaxContentLightLevel));
        BinaryPrimitives.WriteUInt32BigEndian(chunk[(Lead + sizeof(uint))..], Units(levels.MaxFrameAverageLightLevel));
        BinaryPrimitives.WriteUInt32BigEndian(chunk[^sizeof(uint)..], Crc32.HashToUInt32(chunk[sizeof(uint)..^sizeof(uint)]));
        stream.Position = at;
        stream.Write(chunk);
        stream.Position = end;

        static uint Units(double? nits) => uint.CreateSaturating(double.Round((nits ?? 0d) * 10_000d, MidpointRounding.ToEven));
    }

    private static IO<Unit> Filled<TPixel>(Raster<TPixel> raster, PixelFrame frame, (int Top, int Bottom) band, int top, OutputDepth depth) where TPixel : unmanaged, IPixelType<TPixel>
        => IO.lift(environment => ignore(Parallel.For(band.Top, band.Bottom, new ParallelOptions { CancellationToken = environment.Token },
            y => Stored(frame, y, depth, MemoryMarshal.AsBytes(raster.Row(y - top))))));

    private static void Stored(PixelFrame frame, int y, OutputDepth depth, Span<byte> row) {
        using SpanOwner<float> samples = SpanOwner<float>.Allocate(row.Length / depth.SampleBytes);
        frame.Samples(y, samples.Span);
        depth.Encode(samples.Span, row);
    }

    [Description("A JPEG by the one coder that takes every sampling and color")]
    private static IO<Unit> Sampled(PictureFile.Raster file, FileMetadata metadata, Stream stream)
        => (from described in IO.lift(Described(new RasterMetadata(), metadata, file.Pixels.Content, (encoding, created) => file.Color.Tag(encoding, created)))
            from image in use(() => new SixLabors.ImageSharp.Image<Rgb24>(s_unlimited.Value, file.Pixels.Extent.Width, file.Pixels.Extent.Height))
            from stated in IO.lift(() => {
                image.Metadata.ExifProfile = new ExifProfile(described.Exif?.ToBytes().ToArray());
                image.Metadata.IccProfile = described.IccProfile.IsEmpty ? null : new IccProfile(described.IccProfile.ToArray());
                metadata.Density.Iter(density => (image.Metadata.HorizontalResolution, image.Metadata.VerticalResolution) = (density, density));
            })
            from filled in PixelReader.Bands(Seq(file.Pixels), 1, (_, band, frame) => IO.lift(environment => ignore(Parallel.For(band.Top, band.Bottom,
                new ParallelOptions { CancellationToken = environment.Token }, y => Stored(frame, y, OutputDepth.UInt8, MemoryMarshal.AsBytes(image.DangerousGetPixelRowMemory(y).Span))))))
            from saved in IO.liftAsync(environment => image.SaveAsync(stream, new SixLabors.ImageSharp.Formats.Jpeg.JpegEncoder { Quality = file.Quality, ColorType = file.Color.Type }, environment.Token).ToUnit())
            select saved).Bracket();

    // --- [GAIN_MAPS]

    internal static IO<Unit> Written(PictureFile.GainMap file, FileMetadata metadata, Stream stream)
        => (from coder in IO.lift(Fault.Unless(file.Container.Lossy, ImagingReason.Unsupported, file.Container).Bind(_ => Coding(file.Container)))
            from encoding in IO.lift(file.Pixels.Content.Encoding.ToFin(Fault.Of(ImagingReason.Unsupported, file.Pixels.Content)))
            from light in Held(file.Pixels, ColorEncoding.Linear(encoding.Gamut), metadata)
            from standard in file.Standard.Match(
                Some: pixels => Held(pixels, new ColorEncoding(encoding.Gamut, Transfer.Gamma.Srgb), metadata).Map(static Raster (shown) => shown),
                None: () => use(Raster () => light.Derive(steps => steps.ToneMap().ConvertColor(encoding.Gamut == Gamut.StandardRgb ? ColorProfile.Srgb : ColorProfile.DisplayP3))))
            from written in IO.lift(environment => {
                standard.Metadata.GainMap = GainMap.Create(light, standard);
                standard.Save(stream, coder.Format, coder.Options(new(file.Pixels, file.Container, OutputDepth.UInt8) { Quality = file.Quality }, arg2: false), progress: null, environment.Token);
                return unit;
            })
            select written).Bracket();

    private static IO<Raster<RgbaF32>> Held(PixelReader pixels, ColorEncoding encoding, FileMetadata metadata)
        => from raster in use(() => Raster.Create<RgbaF32>(pixels.Extent.Width, pixels.Extent.Height, s_context))
           from described in IO.lift(Described(raster.Metadata, metadata, pixels.Content.Encoded(encoding),
               static (held, created) => held.Transfer is Transfer.Linear ? Option<IccProfile>.None : Profiled(held, created)))
           from filled in PixelReader.Bands(Seq(pixels), 1, (_, band, frame) => IO.lift(frame.Converted(encoding)).Bind(converted => Filled(raster, converted, band, 0, OutputDepth.Float32)))
           from tagged in IO.lift(() => {
               described.ColorSpace = encoding.Transfer is Transfer.Linear ? ColorSpaceHint.Linear : ColorSpaceHint.Unknown;
               described.Primaries = Primaries(encoding.Gamut);
           })
           select raster;
}
