using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Testing;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DeliveryFormat {
    Png16,
    FloatTiff,
    ExrBeautyZip,
    ExrGuidesZip,
    ExrMultipartZip,
}

// --- [SERVICES] ------------------------------------------------------------------------

public class ImageFileBenchmarks : CodecBenchmarks<ImageFile, PixelFrame> {

    // --- [INPUT]

    [ParamsAllValues]
    public PictureSize Size { get; init; }

    [ParamsAllValues]
    public DeliveryFormat Format { get; init; }

    private protected override ImageFile Image {
        get {
            PixelExtent extent = Plates.Extent(Size);
            ColorEncoding linear = new(Gamut.Acescg, new Transfer.Linear());
            return Format switch {
                DeliveryFormat.Png16 => new ImageFile.Raster(
                    Plates.Frame(extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb)), Alpha: true, new RasterCodec.Png(Wide: true)),
                DeliveryFormat.FloatTiff => new ImageFile.Tiff(Plates.Frame(extent, new PixelContent.Colors(AlphaConvention.Straight, linear)), OutputDepth.Float32, Alpha: true),
                DeliveryFormat.ExrBeautyZip or DeliveryFormat.ExrGuidesZip or DeliveryFormat.ExrMultipartZip => Render(Plates.Render(extent)),
            };

            ImageFile.Exr Render(RenderPlates plates) {
                PixelContent.Colors colors = new(AlphaConvention.Associated, linear);
                ExrLayer<PixelFrame> beauty = new(
                    nameof(plates.Beauty), new PixelFrame(default, extent, extent, colors, PixelSamples.Fill(plates.Beauty.AsMemory())), ExrChannels.Rgba);
                return new ImageFile.Exr(Format is DeliveryFormat.ExrBeautyZip ? [beauty] : [
                    beauty,
                    new(nameof(plates.Albedo), new PixelFrame(default, extent, extent, colors, PixelSamples.Fill(plates.Albedo.AsMemory())), ExrChannels.Rgb),
                    new(nameof(plates.Normal), new PixelFrame(default, extent, extent, new PixelContent.Values(), PixelSamples.Fill(plates.Normal.AsMemory())), ExrChannels.Xyz),
                ], OutputDepth.Float16, ExrCompression.Zip, Multipart: Format is DeliveryFormat.ExrMultipartZip);
            }
        }
    }

    [Benchmark]
    public override PixelFrame Read() => ImageFile.Read(SavedPath, Format is DeliveryFormat.Png16 or DeliveryFormat.FloatTiff ? None : Some(nameof(RenderPlates.Beauty))).Run();

    // --- [VERIFICATION]

    private protected override void Validate(ImageFile image, PixelFrame decoded)
        => DigestValidator.Require(nameof(Read), image switch {
            ImageFile.Raster raster => Holds(raster.Frame, decoded, OutputDepth.UInt16),
            ImageFile.Tiff tiff => Holds(tiff.Frame, decoded, OutputDepth.Float32),
            ImageFile.Exr exr => Holds(exr.Layers[0].Pixels, decoded, OutputDepth.Float16)
                && exr.Layers.Tail.ForAll(layer => Holds(layer.Pixels, ImageFile.Read(SavedPath, layer.Name).Run(),
                    layer.Channels == ExrChannels.Xyz ? OutputDepth.Float32 : OutputDepth.Float16)),
            ImageFile.Dng or ImageFile.Document => false,
        });

    private protected override ulong Digest(PixelFrame decoded) => Plates.Digest(nameof(Read), MemoryMarshal.Cast<float, Vector4>(decoded.Block));
}
