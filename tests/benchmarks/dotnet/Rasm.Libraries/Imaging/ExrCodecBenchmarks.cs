using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using BenchmarkDotNet.Engines;
using Microsoft.IO;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Libraries.Benchmarks.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ExrLayers { Beauty = 0, FourAov = 1, FiveAov = 2 }
public enum TiffResolution { SquareUInt16 = 0, FullHdFloat32 = 1 }
public enum RasterFormat { PngSquare = 0, JpegFullHd = 1 }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ExrRegime(string Name, ExrCompression Compression, OutputDepth Depth, ExrLayers Layers, int Width, int Height) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Imaging", "Codec")]
public class ExrCodecBenchmarks {

    // --- [FIXTURES]

    private readonly RecyclableMemoryStream _writeBuffer = ProceduralFixtures.Streams.GetStream(nameof(ExrCodecBenchmarks));
    private readonly Consumer _consumer = new();
    private ImageFile.Exr? _exr;
    private string _path = "";

    [ParamsSource(nameof(Regimes))]
    public ExrRegime Regime { get; init; } = Regimes().First();

    public static IEnumerable<ExrRegime> Regimes() => [
        new("Zip_F16_Single_1536x1024", ExrCompression.Zip, OutputDepth.Float16, ExrLayers.Beauty, 1_536, 1_024),
        new("Piz_F16_Single_1536x1024", ExrCompression.Piz, OutputDepth.Float16, ExrLayers.Beauty, 1_536, 1_024),
        new("Pxr24_F32_Single_1536x1024", ExrCompression.Pxr24, OutputDepth.Float32, ExrLayers.Beauty, 1_536, 1_024),
        new("B44A_F16_Single_1536x1024", ExrCompression.B44A, OutputDepth.Float16, ExrLayers.Beauty, 1_536, 1_024),
        new("Zip_F16_Multi4Aov_1920x1080", ExrCompression.Zip, OutputDepth.Float16, ExrLayers.FourAov, 1_920, 1_080),
        new("Zip_F16_Single_3840x2160", ExrCompression.Zip, OutputDepth.Float16, ExrLayers.Beauty, 3_840, 2_160),
        new("Zip_F16_Multi5Aov_3840x2160", ExrCompression.Zip, OutputDepth.Float16, ExrLayers.FiveAov, 3_840, 2_160),
    ];

    [GlobalSetup]
    public void PrepareFixtures() {
        _exr = BuildExr(Regime);
        _path = Path.Combine(Path.GetTempPath(), $"rasm-exr-benchmark-{Guid.NewGuid():N}.exr");
        using (FileStream file = File.Create(_path))
            _ = ProceduralFixtures.Required(_exr).Write(ImagingFixtures.Metadata, file).Run();
        foreach (ExrLayer<PixelFrame> layer in ProceduralFixtures.Required(_exr).Layers) {
            PixelFrame decoded = ImageFile.Read(_path, layer.Name).Run();
            DigestValidator.RequireEqual("Imaging.Exr.Width", Regime.Width, decoded.Extent.Width);
            DigestValidator.RequireEqual("Imaging.Exr.Height", Regime.Height, decoded.Extent.Height);
            ulong expected = SampleDigest(decoded);
            DigestValidator.RequireNonZeroDigest(Regime.Name, expected);
            DigestValidator.RequireEqual(Regime.Name, expected, SampleDigest(ImageFile.Read(_path, layer.Name).Run()));
            VerifyChannels(layer, decoded, Regime);
        }
        DigestValidator.RequireEqual("Imaging.Exr.WriteSize", new FileInfo(_path).Length, WriteExrToMemory());
    }

    [GlobalCleanup]
    public void Cleanup() {
        if (_path.Length > 0)
            File.Delete(_path);
        _writeBuffer.Dispose();

    }

    // --- [BENCHMARKS]

    [Benchmark]
    public long WriteExrToMemory() {
        _writeBuffer.Position = 0L;
        _writeBuffer.SetLength(0L);
        _ = ProceduralFixtures.Required(_exr).Write(ImagingFixtures.Metadata, _writeBuffer).Run();
        return _writeBuffer.Length;
    }

    [Benchmark]
    public void DecodeExrFileLayers() {
        foreach (ExrLayer<PixelFrame> layer in ProceduralFixtures.Required(_exr).Layers)
            _consumer.Consume(ImageFile.Read(_path, layer.Name).Run());
    }

    // --- [GENERATORS]

    private static ImageFile.Exr BuildExr(ExrRegime regime) {
        Seq<(string Name, ExrChannels Channels)> layers = regime.Layers switch {
            ExrLayers.Beauty => [("beauty", ExrChannels.Rgba)],
            ExrLayers.FourAov => [("beauty", ExrChannels.Rgba), ("albedo", ExrChannels.Rgb), ("normal", ExrChannels.Xyz), ("depth", ExrChannels.Z)],
            ExrLayers.FiveAov => [("beauty", ExrChannels.Rgba), ("albedo", ExrChannels.Rgb), ("normal", ExrChannels.Xyz), ("depth", ExrChannels.Z), ("position", ExrChannels.Xyz)],

        };
        return new ImageFile.Exr(layers.Map((layer, index) => new ExrLayer<PixelFrame>(layer.Name, ImagingFixtures.Frame(regime.Width, regime.Height, (uint)(42 + index)), layer.Channels)).Strict(), regime.Depth, regime.Compression, Some(Gamut.Acescg), Multipart: layers.Count > 1);
    }

    private static ulong SampleDigest(PixelFrame frame) {
        ReadOnlySpan<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(frame.Block);
        Span<Vector4> sample = stackalloc Vector4[257];
        for (int index = 0; index < sample.Length; index++)
            sample[index] = pixels[(int)((long)index * (pixels.Length - 1) / (sample.Length - 1))];
        return DigestValidator.HashSpan(sample);
    }

    private static void VerifyChannels(ExrLayer<PixelFrame> layer, PixelFrame decoded, ExrRegime regime) {
        ReadOnlySpan<Vector4> source = MemoryMarshal.Cast<float, Vector4>(layer.Pixels.Block);
        ReadOnlySpan<Vector4> actual = MemoryMarshal.Cast<float, Vector4>(decoded.Block);
        bool color = layer.Channels == ExrChannels.Rgba || layer.Channels == ExrChannels.Rgb;
        float tolerance = regime.Compression == ExrCompression.B44A ? 0.5f : 0.004f;
        for (int index = 0; index < actual.Length; index += int.Max(1, actual.Length / 257)) {
            Vector4 expected = source[index];
            Vector4 received = actual[index];
            Vector3 rgb = expected switch {
                _ when layer.Channels == ExrChannels.Z => new Vector3(expected.X),
                { W: > 0f and < 1f } when layer.Channels == ExrChannels.Rgb => new Vector3(expected.X, expected.Y, expected.Z) * expected.W,
                _ => new Vector3(expected.X, expected.Y, expected.Z),
            };
            Vector4 target = new(rgb, layer.Channels == ExrChannels.Rgba ? expected.W : 1f);
            DigestValidator.Require("Imaging.Exr.ChannelSamples", (color && expected.W is not (>= 0.1f and <= 1f)) || Vector4.Distance(target, received) <= tolerance * float.Max(1f, target.Length()));
        }
    }
}

[BenchmarkCategory("Imaging", "Codec")]
public class RasterCodecBenchmarks {

    // --- [FIXTURES]

    private static readonly PixelFrame s_mediumFrame = ImagingFixtures.Frame(1_024, 1_024, seed: 71u);
    private static readonly PixelFrame s_hdFrame = ImagingFixtures.Frame(1_920, 1_080, seed: 73u);
    private static readonly ImageFile.Tiff s_tiffMedium = new(s_mediumFrame, OutputDepth.UInt16, Some(ImageFile.ReadEncoding), Alpha: true);
    private static readonly ImageFile.Tiff s_tiffHd = new(s_hdFrame, OutputDepth.Float32, Some(new ColorEncoding(Gamut.Acescg, new Transfer.Linear())), Alpha: true);
    private static readonly ImageFile.Raster s_pngMedium = new(s_mediumFrame, Some(ImageFile.ReadEncoding), Alpha: true, new RasterCodec.Png(Wide: false));
    private static readonly ImageFile.Raster s_jpegHd = new(s_hdFrame, Some(ImageFile.ReadEncoding), Alpha: false, RasterCodec.Jpeg.Validated(90, JpegColor.Ratio444).ThrowIfFail());
    private readonly RecyclableMemoryStream _writeBuffer = ProceduralFixtures.Streams.GetStream(nameof(RasterCodecBenchmarks));

    [GlobalSetup]
    public void VerifyOracles() {
        DigestValidator.Require("Imaging.Tiff.Sensitivity", WriteTiff(TiffResolution.FullHdFloat32) > WriteTiff(TiffResolution.SquareUInt16) * 2L);
        DigestValidator.Require("Imaging.Raster.Png", WriteRaster(RasterFormat.PngSquare) > 10_000L);
        DigestValidator.Require("Imaging.Raster.Jpeg", WriteRaster(RasterFormat.JpegFullHd) > 10_000L);
    }

    [GlobalCleanup]
    public void Cleanup() => _writeBuffer.Dispose();

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(TiffResolution.SquareUInt16)]
    [Arguments(TiffResolution.FullHdFloat32)]
    public long WriteTiff(TiffResolution resolution) => Write(resolution is TiffResolution.FullHdFloat32 ? s_tiffHd : s_tiffMedium);

    [Benchmark]
    [Arguments(RasterFormat.PngSquare)]
    [Arguments(RasterFormat.JpegFullHd)]
    public long WriteRaster(RasterFormat format) => Write(format is RasterFormat.JpegFullHd ? s_jpegHd : s_pngMedium);

    private long Write(ImageFile file) {
        _writeBuffer.Position = 0L;
        _writeBuffer.SetLength(0L);
        _ = file.Write(ImagingFixtures.Metadata, _writeBuffer).Run();
        return _writeBuffer.Length;
    }
}
