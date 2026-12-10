using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "ComputeFusion")]
public class ComputeFusionBenchmarks : IDisposable {

    // --- [FIXTURES]

    private static readonly ColorTransform s_fusedPipeline = BuildFusedPipeline();
    private static readonly PixelPass s_fusedPass = new PixelPass.Point(new PixelPass.Frame(), s_fusedPipeline);
    private static readonly Measurement s_histogram = new Measurement.Scope(Scope.Histogram.Validated(binsPerStop: 16, topStop: 8, Gamut.Acescg).ThrowIfFail());
    private static readonly Measurement s_whiteStat = new Measurement.Luminance(FrameStatistic.White, Gamut.Acescg);
    private static readonly PixelPass s_upscaleTo4k = new PixelPass.Upscaled(new PixelPass.Frame(), MetalFixtures.UltraHd, new UpscaleMethod.Spatial(UpscaleColorMode.Hdr));

    private IMTLDevice? _device;
    private PassEncoder? _encoder;
    private MetalTexturePair? _hd;
    private MetalTexturePair? _uhd;
    private IMTLTexture? _upscaleOutput;
    private FrameTextures? _upscaleFrame;
    private PixelPass.Data? _hdData;
    private PixelPass.Data? _uhdData;

    [GlobalSetup]
    public void PrepareGpu() {
        _device = MetalFixtures.RequireDevice();
        _encoder = PassEncoder.For(_device).Run();
        Vector4[] hdPixels = ProceduralFixtures.CreateHdrPlate(MetalFixtures.FullHd.Width, MetalFixtures.FullHd.Height, seed: 211u);
        Vector4[] uhdPixels = ProceduralFixtures.CreateHdrPlate(MetalFixtures.UltraHd.Width, MetalFixtures.UltraHd.Height, seed: 212u);
        _hd = new MetalTexturePair(_device, MetalFixtures.FullHd, hdPixels);
        _uhd = new MetalTexturePair(_device, MetalFixtures.UltraHd, uhdPixels);
        _upscaleOutput = MetalFixtures.CreateTexture(_device, MetalFixtures.UltraHd, new Vector4[MetalFixtures.UltraHd.Width * MetalFixtures.UltraHd.Height]);
        _upscaleFrame = new FrameTextures(_hd.Read, _upscaleOutput, []);
        _hdData = MetalFixtures.DataPass(hdPixels, MetalFixtures.FullHd);
        _uhdData = MetalFixtures.DataPass(uhdPixels, MetalFixtures.UltraHd);

        DigestValidator.RequireNonZeroDigest("Metal.ComputeFusion.HD", RunFusedColorPipeline(ultraHd: false));
        DigestValidator.RequireNonZeroDigest("Metal.ComputeFusion.UHD", RunFusedColorPipeline(ultraHd: true));
        DigestValidator.Require("Metal.Reduction.Histogram", MeasureHistogramAndWhiteLevel(ultraHd: false) > 0d);
        DigestValidator.RequireNonZeroDigest("Metal.MetalFX.SpatialUpscale", MetalFxSpatialUpscale1080To4k());
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _upscaleOutput?.Dispose();
        _uhd?.Dispose();
        _hd?.Dispose();
        _encoder?.Dispose();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public ulong RunFusedColorPipeline(bool ultraHd) {
        PassEncoder encoder = Optional(_encoder).ToFin(Error.New("PassEncoder not initialized.")).ThrowIfFail();
        MetalTexturePair target = Optional(ultraHd ? _uhd : _hd).ToFin(Error.New("Texture pair not initialized.")).ThrowIfFail();
        MetalFixtures.ExecuteAndWait(encoder, s_fusedPass, target.Textures);
        return target.SampleOutputDigest();
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public double MeasureHistogramAndWhiteLevel(bool ultraHd) {
        PixelPass source = Optional(ultraHd ? _uhdData : _hdData).ToFin(Error.New("Source pass not initialized.")).ThrowIfFail();
        MeasuredValue histogram = PassEncoder.Measure(source, s_histogram).Run();
        MeasuredValue white = PassEncoder.Measure(source, s_whiteStat).Run();
        double statScore = white is MeasuredValue.Statistic stat ? stat.Value.X + stat.Value.Y + stat.Value.Z : 0d;
        return statScore + (histogram is not null ? 1d : 0d);
    }

    [Benchmark]
    public ulong MetalFxSpatialUpscale1080To4k() {
        PassEncoder encoder = Optional(_encoder).ToFin(Error.New("PassEncoder not initialized.")).ThrowIfFail();
        FrameTextures frame = Optional(_upscaleFrame).ToFin(Error.New("Upscale frame not initialized.")).ThrowIfFail();
        IMTLTexture output = Optional(_upscaleOutput).ToFin(Error.New("Upscale texture not initialized.")).ThrowIfFail();
        MetalFixtures.ExecuteAndWait(encoder, s_upscaleTo4k, frame);
        return MetalFixtures.SampleCornerDigest(output, MetalFixtures.UltraHd);
    }

    // --- [GENERATORS]

    private static ColorTransform BuildFusedPipeline() {
        ColorTransform cube = LutFormat.Cube.Decode(ProceduralFixtures.CreateCubeLutBytes(33)).ThrowIfFail();
        return ColorTransform.Of([
            new ColorTransform.Affine(Matrix4x4.CreateScale(1.12f, 1.02f, 0.96f)),
            new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(1.04f, 1.0f, 0.97f), new(0.01f), new(1.05f), 1.08f),
            new ColorTransform.PbrNeutral(),
            cube,
            Transfer.Gamma.Srgb.Encode,
        ]);
    }
}
