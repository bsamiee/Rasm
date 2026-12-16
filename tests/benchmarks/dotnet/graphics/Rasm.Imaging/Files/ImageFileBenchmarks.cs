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

public enum ImageFormat {
    Jpeg420,
    Png8,
    Png16,
    FloatTiff,
    BeautyZip,
    GuidesZip,
    GuidesPiz,
    MultipartZip,
}

public class ImageFileBenchmarks : ImageFileWriteBenchmarks {
    private TemporaryFolder? _folder;
    private string? _path;
    private Option<string> _layer;
    private ulong _expected;

    [Params(1, 2)]
    public int Scale { get; init; }

    [ParamsAllValues]
    public ImageFormat Format { get; init; }

    private PixelExtent Extent => PixelExtent.Validated(PixelExtent.Reference.Width * Scale, PixelExtent.Reference.Height * Scale).ThrowIfFail();

    private protected override ImageFile Image {
        get {
            PixelExtent extent = Extent;
            ColorEncoding linear = new(Gamut.Acescg, new Transfer.Linear());
            return Format switch {
                ImageFormat.Jpeg420 => new ImageFile.Raster(Plate(ColorEncoding.Srgb), Alpha: false, RasterCodec.Jpeg.Validated(90, JpegColor.Ratio420).ThrowIfFail()),
                ImageFormat.Png8 or ImageFormat.Png16 => new ImageFile.Raster(Plate(ColorEncoding.Srgb), Alpha: true, new RasterCodec.Png(Format is ImageFormat.Png16)),
                ImageFormat.FloatTiff => new ImageFile.Tiff(Plate(linear), OutputDepth.Float32, Alpha: true),
                ImageFormat.BeautyZip or ImageFormat.GuidesZip or ImageFormat.GuidesPiz or ImageFormat.MultipartZip =>
                    Render(PlateFixtures.CreateNoisyAovSet(extent.Width, extent.Height)),
            };

            PixelFrame Plate(ColorEncoding encoding)
                => new(default, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, encoding), PixelSamples.Fill(PlateFixtures.CreateHdrPlate(extent.Width, extent.Height)));

            ImageFile.Exr Render(NoisyAovBuffers plates) {
                PixelContent.Colors colors = new(AlphaConvention.Associated, linear);
                ExrLayer<PixelFrame> beauty = new(nameof(plates.Color), new PixelFrame(default, extent, extent, colors, PixelSamples.Fill(plates.Color.AsMemory())), ExrChannels.Rgba);
                return new ImageFile.Exr(Format is ImageFormat.BeautyZip ? [beauty] : [
                    beauty,
                    new(nameof(plates.Albedo), new PixelFrame(default, extent, extent, colors, PixelSamples.Fill(plates.Albedo.AsMemory())), ExrChannels.Rgb),
                    new(nameof(plates.Normal), new PixelFrame(default, extent, extent, new PixelContent.Values(), PixelSamples.Fill(plates.Normal.AsMemory())), ExrChannels.Xyz),
                ], OutputDepth.Float16, Format is ImageFormat.GuidesPiz ? ExrCompression.Piz : ExrCompression.Zip, Multipart: Format is ImageFormat.MultipartZip);
            }
        }
    }

    [GlobalSetup(Target = nameof(Read))]
    public void PrepareRead() {
        ImageFile image = Image;
        _layer = image is ImageFile.Exr exr ? exr.Layers[0].Name : None;
        _folder = new TemporaryFolder();
        try {
            _path = Path.Join(_folder.Directory.FullName, Format.ToString());
            using (FileStream stream = File.Create(_path))
                image.Write(FilesFixtures.Metadata, stream).Run();
            PixelFrame frame = Read();
            DigestValidator.RequireEqual(nameof(Read), Extent, frame.Size);
            _expected = PlateFixtures.HashPixels(nameof(Read), MemoryMarshal.Cast<float, Vector4>(frame.Block));
        } catch {
            _folder.Dispose();
            throw;
        }
    }

    [Benchmark]
    public PixelFrame Read() => ImageFile.Read(DigestValidator.Required(_path), _layer).Run();

    [GlobalCleanup(Target = nameof(Read))]
    public void VerifyRead() {
        using TemporaryFolder folder = DigestValidator.Required(_folder);
        DigestValidator.RequireEqual(nameof(Read), _expected, DigestValidator.HashSpan(Read().Block));
    }
}
