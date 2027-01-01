using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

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

public class PictureFileBenchmarks : CodecBenchmarks<PictureFile, PixelFrame> {
    [ParamsAllValues]
    public PictureSize Size { get; init; }

    [ParamsAllValues]
    public DeliveryFormat Format { get; init; }

    private protected override PictureFile Image {
        get {
            PixelExtent extent = Plates.Extent(Size);
            return Format switch {
                DeliveryFormat.Png16 => Raster(ImageFormat.Png, OutputDepth.UInt16, ColorEncoding.Srgb),
                DeliveryFormat.FloatTiff => Raster(ImageFormat.Tiff, OutputDepth.Float32, ColorEncoding.Linear(Gamut.Acescg)),
                DeliveryFormat.ExrBeautyZip => Exr(None),
                DeliveryFormat.ExrGuidesZip => Exr(new Rectangle(0, 0, extent.Width, extent.Height)),
                DeliveryFormat.ExrMultipartZip => Exr(new Rectangle(-extent.Width / 8, extent.Height / 4, extent.Width, extent.Height / 2), multipart: true),
            };

            PictureFile.Raster Raster(ImageFormat format, OutputDepth depth, ColorEncoding encoding)
                => new(Plates.Hdr(extent, new PixelContent.Colors(AlphaConvention.Straight, encoding)), format, depth) { Alpha = true };

            PictureFile.Exr Exr(Option<Rectangle> window, bool multipart = false)
                => new(Plates.Render(extent, Gamut.Acescg, window).Map(static layer => layer.Map<PixelReader>(static frame => frame)).Strict(), OutputDepth.Float16, ExrCompression.Zip, multipart);
        }
    }

    [Benchmark]
    public override PixelFrame Read()
        => PictureFile.Read(SavedPath, Format switch {
            DeliveryFormat.Png16 or DeliveryFormat.FloatTiff => None,
            DeliveryFormat.ExrBeautyZip or DeliveryFormat.ExrGuidesZip or DeliveryFormat.ExrMultipartZip => Some(Plates.Beauty),
        }).Run();

    private protected override void Validate(PictureFile image, PixelFrame decoded) {
        Action validate = image switch {
            PictureFile.Raster raster => () => DigestValidator.Require($"{Format} samples", Holds(Held(raster.Pixels), decoded, raster.Depth)),
            PictureFile.Exr exr => () => ValidateLayers(exr, decoded),
            PictureFile.GainMap or PictureFile.Separations or PictureFile.Document or PictureFile.Dng =>
                throw new InvalidOperationException($"Unexpected codec fixture for {Format}."),
        };
        validate();
    }

    private void ValidateLayers(PictureFile.Exr image, PixelFrame beauty) {
        Seq<ExrPlane> planes = PictureFile.Exr.Open(SavedPath, static file => IO.pure(file.Planes.Strict())).Run();
        DigestValidator.Require($"{Format} layer names", planes.Choose(static plane => plane.Name).Order(StringComparer.Ordinal)
            .SequenceEqual(image.Layers.Choose(static layer => layer.Name).Order(StringComparer.Ordinal), StringComparer.Ordinal));
        _ = image.Layers.Iter(layer => {
            PixelFrame decoded = layer.Name == Some(Plates.Beauty) ? beauty
                : PictureFile.Exr.Open(SavedPath, file => file.Read(planes.Single(plane => plane.Name == layer.Name))).Run();
            string label = $"{Format} {layer.Name.IfNone("")}";
            DigestValidator.Require($"{label} content", layer.Pixels.Content == decoded.Content);
            DigestValidator.Require($"{label} samples", Holds(Held(layer.Pixels), decoded,
                layer.Pixels.Content is PixelContent.Values ? OutputDepth.Float32 : image.Depth));
        });
    }

    private protected override ulong Digest(PixelFrame decoded) => Plates.Digest(nameof(Read), MemoryMarshal.Cast<float, Vector4>(decoded.Block));

    private static PixelFrame Held(PixelReader pixels) => pixels.Read(pixels.Window).Run();
}
