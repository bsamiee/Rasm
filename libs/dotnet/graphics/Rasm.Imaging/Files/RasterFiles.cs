using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Egami;
using Egami.Colors;
using Egami.Formats;
using Egami.Formats.Bmp;
using Egami.Formats.Jpeg;
using Egami.Formats.Tga;
using Egami.Metadata;
using Egami.Pixels;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp.Advanced;
using SixLabors.ImageSharp.Memory;
using SixLabors.ImageSharp.Metadata;
using SixLabors.ImageSharp.Metadata.Profiles.Cicp;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using SixLabors.ImageSharp.PixelFormats;
using Wacton.Unicolour;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RasterFiles {
    private const int RowsAtOnce = 64;
    private static readonly ExifKey s_offsetTime = new((ushort)ExifTag.OffsetTime, ExifIfd.Exif);
    private static readonly EgamiContext s_context = EgamiContext.Default with {
        Limits = SafetyLimits.Default with {
            MaxWidth = int.MaxValue,
            MaxHeight = int.MaxValue,
            MaxPixels = long.MaxValue,
            MaxTotalBytes = long.MaxValue,
            MaxMetadataBytes = int.MaxValue,
        },
    };
    private static readonly Lazy<SixLabors.ImageSharp.Configuration> s_unlimited = new(static () => {
        SixLabors.ImageSharp.Configuration configuration = SixLabors.ImageSharp.Configuration.Default.Clone();
        configuration.MemoryAllocator = MemoryAllocator.Create(new MemoryAllocatorOptions { AllocationLimitMegabytes = 1 << 20 });
        return configuration;
    });

    internal static Seq<string> Extensions { get; } = toSeq(s_context.Formats)
        .Filter(static format => format.Reader is not null && !format.Extensions.Contains(ImageFormat.Heic.Key, StringComparer.Ordinal))
        .Bind(static format => toSeq(format.Extensions)).Map(static extension => $".{extension}").Strict();

    // --- [METADATA]

    private static FileMetadata Stated(RasterMetadata image)
        => FileMetadata.Of(
            Text(image, ExifKey.Software),
            [(Text(image, ExifKey.DateTimeOriginal), Text(image, ExifKey.OffsetTimeOriginal)), (Text(image, ExifKey.DateTime), Text(image, s_offsetTime))],
            Tagged(image, ExifKey.XResolution).Bind(resolution => FileMetadata.DotsPerInch(resolution.AsDouble(),
                    Tagged(image, ExifKey.ResolutionUnit).Map(static unit => (int)unit.AsInteger()).IfNone((int)ResUnit.INCH)))
                || Optional(image.Resolution).Filter(static stated => stated.Unit is not ResolutionUnit.None).Map(static stated => stated.ToPerInch().X),
            toSeq(image.Text).Map(static text => (text.Key, text.Value)) + Text(image, ExifKey.ImageDescription).ToSeq().Bind(FileMetadata.Fielded));

    private static Option<ExifEntry> Tagged(RasterMetadata image, ExifKey key)
        => Optional(image.Exif).Bind(exif => exif.TryGet(key, out ExifEntry? entry) ? Some(entry) : None);

    private static Option<string> Text(RasterMetadata image, ExifKey key) => Tagged(image, key).Map(static entry => entry.AsString());

    private static Fin<RasterMetadata> Described(FileMetadata metadata)
        => metadata.Description.Map(description => {
            ExifData exif = new();
            metadata.Software.Iter(software => exif.Set(ExifKey.Software, software));
            description.Iter(text => exif.Set(ExifKey.ImageDescription, text));
            metadata.Stamp.Iter(stamp => {
                exif.Set(ExifKey.DateTime, stamp);
                exif.Set(ExifKey.DateTimeOriginal, stamp);
            });
            metadata.Zone.Iter(zone => exif.Set(ExifKey.OffsetTimeOriginal, zone));
            return new RasterMetadata { Exif = exif, Resolution = metadata.Density.Map(static density => new Resolution(density, density, ResolutionUnit.PerInch)).ToNullable() };
        });

    internal static void Describe(ImageMetadata image, PixelContent content, FileMetadata metadata, Option<IccProfile> profile) {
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
        exif.SetValue(ExifTag.ColorSpace, content.Encoding == Some(ColorEncoding.Srgb) ? (ushort)1 : ushort.MaxValue);
        image.ExifProfile = exif;
        profile.Iter(icc => image.IccProfile = icc);
    }

    // --- [READING]

    internal static IO<OpenedImage> Image(ImageBytes bytes, string path, Option<AlphaConvention> declared = default, ReaderOptions? stated = null)
        => IO.lift(() => {
            ReaderOptions basis = stated ?? ReaderOptions.Default;
            RasterMetadata metadata = Raster.ReadMetadata(ImageFile.Reader(bytes), s_context, basis);
            RasterInfo info = Raster.Probe(ImageFile.Reader(bytes), s_context, basis with { Hdr = new HdrDecode() });
            bool expands = info.Layout == RgbaF16.Layout;
            return new OpenedImage(Stated(metadata), IO.pure(Seq<string>()), reading => reading.Layer.Match(
                Some: static layer => IO.fail<PixelStream>(Fault.Of(ImagingReason.NoSamples, layer)),
                None: () => expands && !reading.Values ? Expanded(bytes, path, metadata, info, reading) : Pixels(bytes, path, metadata, info, reading, declared, basis))) {
                Standard = Some(Pixels(bytes, path, metadata, info, new ImageReading(), declared, basis)).Filter(_ => expands),
            };
        });

    private static IO<PixelStream> Pixels(ImageBytes bytes, string path, RasterMetadata metadata, RasterInfo info, ImageReading reading,
        Option<AlphaConvention> declared, ReaderOptions basis)
        => from stated in IO.lift(reading.Values ? Fin.Succ(Option<ColorEncoding>.None) : EncodingOf(metadata))
           from extent in IO.lift(PixelExtent.Validated(info.Width, info.Height))
           let converts = !reading.Values && stated.IsNone
           let options = basis with {
               Recovery = converts && !reading.Partial ? RecoveryMode.Strict : RecoveryMode.Lenient,
               ConvertColorTo = converts ? ColorProfile.Srgb : null,
           }
           let content = reading.Values ? new PixelContent.Values()
               : (PixelContent)new PixelContent.Colors(declared.IfNone(info.HasAlpha ? AlphaConvention.Straight : AlphaConvention.Opaque), stated | Some(ColorEncoding.Srgb))
           let limited = !reading.Values && metadata.CodePoints is { FullRange: false, MatrixCoefficients: 0 } ? Some(Expanding.Of(info.Layout.BitsPerChannel)) : None
           from rows in use(() => new Rows(() => RasterDecoder.Open(ImageFile.Reader(bytes), s_context, options)))
           let stored = PixelStream.Declared(extent, content) with {
               Read = region => IO.lift(Fin<PixelFrame> (environment) => PixelExtent.Validated(region.Width, region.Height).Bind(size => {
                   (PixelFrame frame, Memory2D<Vector4> canvas) = PixelFrame.Blank(region.Location, size, extent, content);
                   ImmutableArray<PixelDamage> damage = rows.Read(region, canvas, environment.Token);
                   limited.Iter(kernel => Range(0, canvas.Height).Iter(y => canvas.Span.GetRowSpan(y).Into(canvas.Span.GetRowSpan(y), kernel)));
                   return frame.Checked(path, reading.Partial, damage);
               })),
           }
           select stored.Turned((int)info.Orientation);

    private static IO<PixelStream> Expanded(ImageBytes bytes, string path, RasterMetadata metadata, RasterInfo info, ImageReading reading)
        => (from raster in use(() => Raster.Load<RgbaF32>(ImageFile.Reader(bytes), s_context, new ReaderOptions { Hdr = new HdrDecode() }))
            from encoding in IO.lift(EncodingOf(raster.Metadata))
            from extent in IO.lift(PixelExtent.Validated(raster.Width, raster.Height))
            from frame in PixelFrame.Filled(extent, new PixelContent.Colors(AlphaConvention.Opaque, encoding), canvas => IO.lift(() =>
                Range(0, canvas.Height).Iter(y => MemoryMarshal.Cast<RgbaF32, Vector4>(raster.Row(y)).CopyTo(canvas.Span.GetRowSpan(y)))))
            from judged in IO.lift(frame.Checked(path, reading.Partial, Noted(raster.Metadata, metadata.Warnings.Count, frame.Window)))
            select (PixelStream)judged.Turned((int)info.Orientation)).Bracket();

    private static IEnumerable<PixelDamage> Noted(RasterMetadata metadata, int known, Rectangle area)
        => metadata.Warnings.Skip(known).Select(warning => new PixelDamage(area, Error.New(warning.Message)));

    private static Fin<Option<ColorEncoding>> EncodingOf(RasterMetadata metadata)
        => metadata switch {
            { CodePoints: { } stated } => ColorEncoding.Of(new CicpProfile(stated.Primaries, stated.TransferCharacteristics, matrixCoefficients: 0, fullRange: true)).Map(Some),
            { IccProfile.IsEmpty: false } => ColorEncoding.Of(new IccProfile(metadata.IccProfile.ToArray())),
            _ => metadata.GetColorProfile() switch {
                var profile when profile.IsEquivalentTo(ColorProfile.Srgb) => Some(ColorEncoding.Srgb),
                var profile => ColorEncoding.Of(new IccProfile(profile.ToIcc())),
            },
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

    // --- [WRITING]

    internal static Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> Implied { get; } =
        static (encoding, _) => encoding == ColorEncoding.Srgb ? Option<IccProfile>.None : Untagged(encoding);

    internal static Fin<Option<IccProfile>> Profiled(ColorEncoding encoding, Option<DateTimeOffset> created) => encoding.Icc(created).ToFin(Untagged(encoding)).Map(Some);

    internal static Fault<ImagingReason> Untagged(ColorEncoding encoding) => Fault.Of(ImagingReason.Unsupported, encoding);

    internal static IO<Unit> Written(ImageFile.Bmp file, FileMetadata metadata, Stream stream)
        => Written(file.Pixels, file.Alpha, BmpFormat.Info, new BmpWriterOptions { PixelFormat = file.Alpha ? BmpPixelFormat.Bgra32 : BmpPixelFormat.Bgr24 }, Profiled, metadata, stream);

    internal static IO<Unit> Written(ImageFile.Targa file, FileMetadata metadata, Stream stream)
        => Written(file.Pixels, file.Alpha, TgaFormat.Info, new TgaWriterOptions { Rle = file.RunLength, PixelFormat = file.Alpha ? TgaPixelFormat.Bgra32 : TgaPixelFormat.Bgr24 },
            Implied, metadata, stream);

    private static IO<Unit> Written(PixelStream pixels, bool alpha, FormatInfo format, WriterOptions options,
        Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> tag, FileMetadata metadata, Stream stream)
        => from described in IO.lift(Described(metadata))
           from profile in IO.lift(pixels.Content.Encoding.Traverse(encoding => tag(encoding, metadata.Created)).As())
           from tagged in IO.lift(() => profile.Flatten().Iter(icc => described.IccProfile = icc.ToByteArray()))
           from written in alpha ? Written<Rgba8>(pixels, format, options, described, stream) : Written<Rgb8>(pixels, format, options, described, stream)
           select written;

    private static IO<Unit> Written<TPixel>(PixelStream pixels, FormatInfo format, WriterOptions options, RasterMetadata metadata, Stream stream) where TPixel : unmanaged, IPixelType<TPixel>
        => (from encoder in use(() => RasterEncoder.Create<TPixel>(stream, format, pixels.Extent.Width, pixels.Extent.Height, options, metadata, s_context))
            from rows in PixelStream.Bands(Seq(pixels), 1, (_, band, frame) => Filled<TPixel>(frame, band)
                .Bind(filled => IO.liftVAsync(environment => encoder.WriteRowsAsync(filled, filled.Height, environment.Token).ToUnit())).Bracket())
            from completed in IO.liftVAsync(environment => encoder.CompleteAsync(environment.Token).ToUnit())
            select completed).Bracket();

    private static IO<Raster<TPixel>> Filled<TPixel>(PixelFrame frame, (int Top, int Bottom) band) where TPixel : unmanaged, IPixelType<TPixel>
        => from raster in use(() => Raster.Create<TPixel>(frame.Extent.Width, band.Bottom - band.Top, s_context))
           from filled in IO.lift(environment => ignore(Parallel.For(band.Top, band.Bottom, new ParallelOptions { CancellationToken = environment.Token },
               y => Stored(frame, y, MemoryMarshal.AsBytes(raster.Row(y - band.Top))))))
           select raster;

    private static void Stored(PixelFrame frame, int y, Span<byte> row) {
        using SpanOwner<float> samples = SpanOwner<float>.Allocate(row.Length);
        frame.Samples(y, samples.Span);
        OutputDepth.UInt8.Encode(samples.Span, row);
    }

    internal static IO<Unit> Written(ImageFile.Jpeg file, FileMetadata metadata, Stream stream)
        => (from description in IO.lift(metadata.Description)
            from profile in IO.lift(file.Pixels.Content.Encoding.Traverse(encoding => file.Codec.Color.Tag(encoding, metadata.Created)).As())
            from image in use(() => new SixLabors.ImageSharp.Image<Rgb24>(s_unlimited.Value, file.Pixels.Extent.Width, file.Pixels.Extent.Height))
            from described in IO.lift(() => {
                Describe(image.Metadata, file.Pixels.Content, metadata, profile.Flatten());
                description.Iter(text => image.Metadata.ExifProfile?.SetValue(ExifTag.ImageDescription, text));
            })
            from filled in PixelStream.Bands(Seq(file.Pixels), 1, (_, band, frame) => IO.lift(environment => ignore(Parallel.For(band.Top, band.Bottom,
                new ParallelOptions { CancellationToken = environment.Token }, y => Stored(frame, y, MemoryMarshal.AsBytes(image.DangerousGetPixelRowMemory(y).Span))))))
            from saved in IO.liftAsync(environment => image.SaveAsync(stream, new SixLabors.ImageSharp.Formats.Jpeg.JpegEncoder { Quality = file.Codec.Quality, ColorType = file.Codec.Color.Type }, environment.Token).ToUnit())
            select saved).Bracket();

    // --- [GAIN_MAPS]

    internal static IO<Unit> Written(ImageFile.GainMap file, FileMetadata metadata, Stream stream)
        => (from codec in IO.lift(JpegCodec.Validated(file.Quality, JpegColor.Ratio420))
            from encoding in IO.lift(file.Pixels.Content.Encoding.ToFin(Fault.Of(ImagingReason.Unsupported, file.Pixels.Content)))
            from light in Held(file.Pixels, ColorEncoding.Linear(encoding.Gamut), metadata)
            from standard in file.Standard.Traverse(pixels => Held(pixels, new ColorEncoding(encoding.Gamut, Transfer.Gamma.Srgb), metadata)).As()
            from written in IO.lift(() => standard.Match(
                Some: shown => {
                    shown.Metadata.GainMap = GainMap.Create(light, shown, GainMapOptions.Default);
                    shown.Save(stream, Egami.Formats.Jpeg.JpegFormat.Info, new JpegWriterOptions { Quality = codec.Quality });
                },
                None: () => light.Save(stream, Egami.Formats.Jpeg.JpegFormat.Info, new JpegWriterOptions { Quality = codec.Quality, GainMap = GainMapOptions.Default })))
            select written).Bracket();

    private static IO<Raster<RgbaF32>> Held(PixelStream pixels, ColorEncoding encoding, FileMetadata metadata)
        => from described in IO.lift(Described(metadata))
           from raster in use(() => Raster.Create<RgbaF32>(pixels.Extent.Width, pixels.Extent.Height, s_context))
           from filled in PixelStream.Bands(Seq(pixels), 1, (_, band, frame) => IO.lift(frame.Converted(encoding)).Bind(converted => IO.lift(environment =>
               ignore(Parallel.For(band.Top, band.Bottom, new ParallelOptions { CancellationToken = environment.Token },
                   y => converted.Samples(y, MemoryMarshal.Cast<RgbaF32, float>(raster.Row(y))))))))
           from tagged in IO.lift(() => {
               RgbConfiguration rgb = encoding.Gamut.Configuration.Rgb;
               (raster.Metadata.Exif, raster.Metadata.Resolution) = (described.Exif, described.Resolution);
               raster.Metadata.ColorSpace = encoding.Transfer is Transfer.Linear ? ColorSpaceHint.Linear : ColorSpaceHint.Unknown;
               raster.Metadata.Primaries = new ColorPrimaries(new(rgb.ChromaticityR.X, rgb.ChromaticityR.Y), new(rgb.ChromaticityG.X, rgb.ChromaticityG.Y),
                   new(rgb.ChromaticityB.X, rgb.ChromaticityB.Y), new(rgb.WhitePoint.Chromaticity.X, rgb.WhitePoint.Chromaticity.Y));
               encoding.Icc(metadata.Created).Filter(_ => encoding.Transfer is not Transfer.Linear).Iter(icc => raster.Metadata.IccProfile = icc.ToByteArray());
           })
           select raster;
}
