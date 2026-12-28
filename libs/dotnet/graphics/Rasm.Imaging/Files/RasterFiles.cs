using System.Collections.Generic;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using SixLabors.ImageSharp.Advanced;
using SixLabors.ImageSharp.Formats;
using SixLabors.ImageSharp.Formats.Bmp;
using SixLabors.ImageSharp.Formats.Jpeg;
using SixLabors.ImageSharp.Formats.Png;
using SixLabors.ImageSharp.Formats.Tga;
using SixLabors.ImageSharp.Metadata;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RasterFiles {
    private static DecoderOptions Preserving { get; } = Decoding(ColorProfileHandling.Preserve);
    private static DecoderOptions Converting { get; } = Decoding(ColorProfileHandling.Convert);

    internal static IEnumerable<string> Extensions { get; } = Preserving.Configuration.ImageFormatsManager.ImageFormats
        .SelectMany(static format => format.FileExtensions).Select(static extension => $".{extension}");

    private static DecoderOptions Decoding(ColorProfileHandling handling)
        => new() { MaxFrames = 1, SegmentIntegrityHandling = SegmentIntegrityHandling.Strict, ColorProfileHandling = handling };

    // --- [METADATA]

    internal static IO<FileMetadata> Described(Stream stream)
        => IO.liftAsync(environment => SixLabors.ImageSharp.Image.IdentifyAsync(Preserving, stream, environment.Token)).Map(static info => Stated(info.Metadata));

    private static FileMetadata Stated(ImageMetadata image)
        => FileMetadata.Of(
            Tagged(image, ExifTag.Software),
            [(Tagged(image, ExifTag.DateTimeOriginal), Tagged(image, ExifTag.OffsetTimeOriginal)), (Tagged(image, ExifTag.DateTime), Tagged(image, ExifTag.OffsetTime))],
            Tagged(image, ExifTag.XResolution).Bind(resolution =>
                FileMetadata.DotsPerInch(resolution.ToDouble(), Tagged(image, ExifTag.ResolutionUnit).IfNone((ushort)ResUnit.INCH))) || Density(image),
            toSeq(image.GetFormatMetadata(PngFormat.Instance).TextData).Map(static text => (Key: text.Keyword, text.Value))
                + Tagged(image, ExifTag.ImageDescription).ToSeq().Bind(FileMetadata.Fielded));

    private static Option<double> Density(ImageMetadata image)
        => (image.ResolutionUnits, image.HorizontalResolution) switch {
            (PixelResolutionUnit.PixelsPerMeter, var dots) => Some(dots * 0.0254d),
            (PixelResolutionUnit.PixelsPerCentimeter, var dots) => Some(dots * 2.54d),
            (PixelResolutionUnit.PixelsPerInch, not ImageMetadata.DefaultHorizontalResolution and var dots) => Some(dots),
            _ => None,
        };

    private static Option<T> Tagged<T>(ImageMetadata image, ExifTag<T> tag)
        => Optional(image.ExifProfile).Bind(exif => exif.TryGetValue(tag, out IExifValue<T>? found) && found.Value is { } held ? Some(held) : None);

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

    internal static IO<PixelFrame> Decoded(Stream stream, string path, Option<AlphaConvention> declaredAlpha = default, bool values = false)
        => from rewound in IO.lift(() => stream.Seek(0, SeekOrigin.Begin))
           from info in IO.liftAsync(environment => SixLabors.ImageSharp.Image.IdentifyAsync(Preserving, stream, environment.Token))
           from chunked in !values && info.Metadata is { DecodedImageFormat: PngFormat, CicpProfile: null, IccProfile: null }
               ? IO.lift(() => PngFiles.Encoding(stream)) : IO.pure(Option<ColorEncoding>.None)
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

    internal static Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> Implied { get; } =
        static (encoding, _) => encoding == ColorEncoding.Srgb ? Option<IccProfile>.None : Untagged(encoding);

    internal static Fin<Option<IccProfile>> Profiled(ColorEncoding encoding, Option<DateTimeOffset> created) => encoding.Icc(created).ToFin(Untagged(encoding)).Map(Some);

    internal static Fault<ImagingReason> Untagged(ColorEncoding encoding) => Fault.Of(ImagingReason.Unsupported, encoding);

    internal static IO<Unit> Written(ImageFile.Jpeg file, FileMetadata metadata, Stream stream)
        => Written<Rgb24>(file.Pixels, file.Codec.Color.Tag, new JpegEncoder { Quality = file.Codec.Quality, ColorType = file.Codec.Color.Type }, metadata, stream);

    internal static IO<Unit> Written(ImageFile.Bmp file, FileMetadata metadata, Stream stream)
        => Written(file.Pixels, file.Alpha, Profiled, new BmpEncoder {
            BitsPerPixel = file.Alpha ? BmpBitsPerPixel.Bit32 : BmpBitsPerPixel.Bit24, SupportTransparency = file.Alpha,
        }, metadata, stream);

    internal static IO<Unit> Written(ImageFile.Targa file, FileMetadata metadata, Stream stream)
        => Written(file.Pixels, file.Alpha, Implied, new TgaEncoder {
            BitsPerPixel = file.Alpha ? TgaBitsPerPixel.Bit32 : TgaBitsPerPixel.Bit24, Compression = file.RunLength ? TgaCompression.RunLength : TgaCompression.None,
        }, metadata, stream);

    private static IO<Unit> Written(PixelStream pixels, bool alpha, Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> tag, IImageEncoder encoder, FileMetadata metadata, Stream stream)
        => alpha ? Written<Rgba32>(pixels, tag, encoder, metadata, stream) : Written<Rgb24>(pixels, tag, encoder, metadata, stream);

    private static IO<Unit> Written<TPixel>(PixelStream pixels, Func<ColorEncoding, Option<DateTimeOffset>, Fin<Option<IccProfile>>> tag, IImageEncoder encoder, FileMetadata metadata, Stream stream)
        where TPixel : unmanaged, IPixel<TPixel>
        => (from description in IO.lift(metadata.Description)
            from profile in IO.lift(pixels.Content.Encoding.Traverse(encoding => tag(encoding, metadata.Created)).As())
            from image in use(() => new SixLabors.ImageSharp.Image<TPixel>(pixels.Extent.Width, pixels.Extent.Height))
            from described in IO.lift(() => {
                Describe(image.Metadata, pixels.Content, metadata, profile.Flatten());
                description.Iter(text => image.Metadata.ExifProfile?.SetValue(ExifTag.ImageDescription, text));
            })
            from filled in PixelStream.Bands(Seq(pixels), 1, (_, band, frame) => IO.lift(environment => ignore(Parallel.For(band.Top, band.Bottom,
                new ParallelOptions { CancellationToken = environment.Token }, y => {
                    using SpanOwner<float> samples = SpanOwner<float>.Allocate(Unsafe.SizeOf<TPixel>() / OutputDepth.UInt8.SampleBytes * image.Width);
                    frame.Samples(y, samples.Span);
                    OutputDepth.UInt8.Encode(samples.Span, MemoryMarshal.AsBytes(image.DangerousGetPixelRowMemory(y).Span));
                }))))
            from saved in IO.liftAsync(environment => image.SaveAsync(stream, encoder, environment.Token).ToUnit())
            select saved).Bracket();
}
