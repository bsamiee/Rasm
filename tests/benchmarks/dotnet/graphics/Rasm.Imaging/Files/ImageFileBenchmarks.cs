using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum DeliveryFormat {
    Png16,
    FloatTiff,
    ExrBeautyZip,
    ExrGuidesZip,
    ExrMultipartZip,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

public class ImageFileBenchmarks : CodecBenchmarks<ImageFile, PixelFrame> {
    [ParamsAllValues]
    public PictureSize Size { get; init; }

    [ParamsAllValues]
    public DeliveryFormat Format { get; init; }

    private protected override ImageFile Image {
        get {
            PixelExtent extent = Plates.Extent(Size);
            ColorEncoding linear = new(Gamut.Acescg, new Transfer.Linear());
            Option<Rectangle> guideWindow = Format switch {
                DeliveryFormat.ExrGuidesZip => new Rectangle(0, 0, extent.Width, extent.Height),
                DeliveryFormat.ExrMultipartZip => new Rectangle(-extent.Width / 8, extent.Height / 4, extent.Width, extent.Height / 2),
                DeliveryFormat.Png16 or DeliveryFormat.FloatTiff or DeliveryFormat.ExrBeautyZip => None,
            };
            return Format switch {
                DeliveryFormat.Png16 => new ImageFile.Png(Plates.Hdr(extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb)), OutputDepth.UInt16, Alpha: true),
                DeliveryFormat.FloatTiff => new ImageFile.Tiff(Plates.Hdr(extent, new PixelContent.Colors(AlphaConvention.Straight, linear)), OutputDepth.Float32, Alpha: true),
                DeliveryFormat.ExrBeautyZip or DeliveryFormat.ExrGuidesZip or DeliveryFormat.ExrMultipartZip => new ImageFile.Exr(
                    Plates.Render(extent, linear.Gamut, guideWindow).Map(static layer => layer.Map<PixelStream>(static frame => frame)).Strict(), OutputDepth.Float16, ExrCompression.Zip,
                    Multipart: Format is DeliveryFormat.ExrMultipartZip),
            };
        }
    }

    [Benchmark]
    public override PixelFrame Read()
        => ImageFile.Read(SavedPath, Format switch {
            DeliveryFormat.Png16 or DeliveryFormat.FloatTiff => None,
            DeliveryFormat.ExrBeautyZip or DeliveryFormat.ExrGuidesZip or DeliveryFormat.ExrMultipartZip => Some(Plates.Beauty),
        }).Run();

    private protected override void Validate(ImageFile image, PixelFrame decoded) {
        Action validate = image switch {
            ImageFile.Png png => () => DigestValidator.Require($"{Format} samples", Holds(Held(png.Pixels), decoded, OutputDepth.UInt16)),
            ImageFile.Tiff tiff => () => DigestValidator.Require($"{Format} samples", Holds(Held(tiff.Pixels), decoded, OutputDepth.Float32)),
            ImageFile.Exr exr => () => ValidateLayers(exr, decoded),
            ImageFile.Separations or ImageFile.Document or ImageFile.Dng or ImageFile.Jpeg or ImageFile.Radiance or ImageFile.Bmp or ImageFile.Targa =>
                throw new InvalidOperationException($"Unexpected codec fixture for {Format}."),
        };
        validate();
    }

    private static PixelFrame Held(PixelStream pixels) => pixels.Read(pixels.Window).Run();

    private void ValidateLayers(ImageFile.Exr image, PixelFrame beauty) {
        Seq<ExrPlane> planes = ImageFile.Exr.Open(SavedPath, static file => IO.pure(file.Planes.Strict())).Run();
        DigestValidator.Require($"{Format} layer names", planes.Choose(static plane => plane.Name).Order(StringComparer.Ordinal)
            .SequenceEqual(image.Layers.Choose(static layer => layer.Name).Order(StringComparer.Ordinal), StringComparer.Ordinal));
        _ = image.Layers.Iter(layer => {
            PixelFrame decoded = layer.Name == Some(Plates.Beauty) ? beauty
                : ImageFile.Exr.Open(SavedPath, file => file.Read(planes.Single(plane => plane.Name == layer.Name))).Run();
            string label = $"{Format} {layer.Name.IfNone("")}";
            DigestValidator.Require($"{label} content", layer.Pixels.Content == decoded.Content);
            DigestValidator.Require($"{label} samples", Holds(Held(layer.Pixels), decoded,
                layer.Pixels.Content is PixelContent.Values ? OutputDepth.Float32 : image.Depth));
        });
    }

    private protected override ulong Digest(PixelFrame decoded) => Plates.Digest(nameof(Read), MemoryMarshal.Cast<float, Vector4>(decoded.Block));
}
