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

public class ImageFileBenchmarks : CodecBenchmarks {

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

    // --- [WRITING]

    [GlobalSetup(Target = nameof(Write))]
    public void PrepareWrite() => PrepareStream(nameof(Write));

    [Benchmark]
    public long Write() => WriteStream();

    [GlobalCleanup(Target = nameof(Write))]
    public void VerifyWrite() => VerifyStream(nameof(Write));

    // --- [READING]

    private Option<string> _layer;
    private ulong _expected;

    [GlobalSetup(Target = nameof(Read))]
    public void PrepareRead() {
        ImageFile image = Image;
        _layer = image is ImageFile.Exr exr ? exr.Layers[0].Name : None;
        try {
            Save(image, Format.ToString());
            PixelFrame frame = Read();
            DigestValidator.RequireEqual(nameof(Read), Plates.Extent(Size), frame.Size);
            _expected = Plates.Digest(nameof(Read), MemoryMarshal.Cast<float, Vector4>(frame.Block));
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public PixelFrame Read() => ImageFile.Read(SavedPath, _layer).Run();

    [GlobalCleanup(Target = nameof(Read))]
    public void VerifyRead() {
        try {
            DigestValidator.RequireEqual(nameof(Read), _expected, DigestValidator.HashSpan(MemoryMarshal.Cast<float, Vector4>(Read().Block)));
        } finally {
            Dispose();
        }
    }
}
