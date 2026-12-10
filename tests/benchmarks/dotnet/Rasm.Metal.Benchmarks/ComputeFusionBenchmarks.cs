using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "ComputeFusion")]
public class ComputeFusionBenchmarks : MetalFixtureBenchmarks {
    private static readonly Scope.Histogram s_histogram = Scope.Histogram.Validated(binsPerStop: 16, topStop: 8, Gamut.Acescg).ThrowIfFail();
    private IMTLTexture? _white;
    private FrameTextures? _whiteFrame;
    private static readonly PixelPass s_whitePass = new PixelPass.Measured(new PixelPass.Frame(), new Measurement.Luminance(FrameStatistic.White, Gamut.Acescg));

    [ParamsAllValues]
    public Resolution Size { get; init; }

    [GlobalSetup(Target = nameof(RunFusedColorPipeline))]
    public void PrepareFusion() {
        ColorTransform cube = LutFormat.Cube.Decode(ProceduralFixtures.CreateCubeLutBytes(33)).ThrowIfFail();
        ColorTransform transform = ColorTransform.Of([
            new ColorTransform.Affine(Matrix4x4.CreateScale(1.12f, 1.02f, 0.96f)),
            new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(1.04f, 1.0f, 0.97f), new(0.01f), new(1.05f), 1.08f),
            new ColorTransform.PbrNeutral(),
            cube,
            Transfer.Gamma.Srgb.Encode,
        ]);
        Prepare(new(MetalFixtures.Extent(Size), new PixelPass.Point(new PixelPass.Frame(), transform), seed: 211u));
    }

    [GlobalSetup(Target = nameof(MeasureHistogramAndWhiteLevel))]
    public void PrepareHistogram() {
        PixelExtent extent = MetalFixtures.Extent(Size);
        PixelExtent histogram = PixelExtent.Validated(s_histogram.Bins, 1).ThrowIfFail();
        Prepare(new(extent, histogram, new PixelPass.Measured(new PixelPass.Frame(), new Measurement.Scope(s_histogram)),
            ProceduralFixtures.CreateHdrPlate(extent.Width, extent.Height, seed: 212u)));
        _white = MetalFixtures.CreateTexture(Fixture.Device, PixelExtent.Validated(1, 1).ThrowIfFail());
        _whiteFrame = Fixture.Frame with { Write = ProceduralFixtures.Required(_white) };
        MetalFixtures.ExecuteAndWait(Fixture.Encoder, s_whitePass, ProceduralFixtures.Required(_whiteFrame));
        VerifyHistogram();
    }

    [GlobalSetup(Target = nameof(ComparePsnrAndNrmse))]
    public void PrepareComparison() {
        PixelExtent extent = MetalFixtures.Extent(Size);
        PixelExtent comparison = PixelExtent.Validated(extent.Width, extent.Height + 1).ThrowIfFail();
        Vector4[] pixels = [.. ProceduralFixtures.CreateHdrPlate(extent.Width, extent.Height, seed: 213u).Select(static p => p with { W = 1f })];
        PixelPass test = new PixelPass.Frame();
        PixelPass reference = new PixelPass.Point(test, new ColorTransform.Affine(Matrix4x4.CreateTranslation(0.1f, 0.1f, 0.1f)));
        Prepare(new(extent, comparison, new PixelPass.Measured(test, new Measurement.Comparison(reference)), pixels));
        VerifyComparison();
    }

    [Benchmark]
    public MTLCommandBufferStatus RunFusedColorPipeline() => Fixture.Run();

    [Benchmark]
    public MTLCommandBufferStatus MeasureHistogramAndWhiteLevel() {
        MetalPassFixture fixture = Fixture;
        fixture.Run();
        return MetalFixtures.ExecuteAndWait(fixture.Encoder, s_whitePass, ProceduralFixtures.Required(_whiteFrame));
    }

    [Benchmark]
    public MTLCommandBufferStatus ComparePsnrAndNrmse() => Fixture.Run();

    [GlobalCleanup(Target = nameof(RunFusedColorPipeline))]
    public void CleanupFusion() => VerifyAndDispose();

    [GlobalCleanup(Target = nameof(MeasureHistogramAndWhiteLevel))]
    public void CleanupHistogram() => VerifyAndDispose(VerifyHistogram);

    [GlobalCleanup(Target = nameof(ComparePsnrAndNrmse))]
    public void CleanupComparison() => VerifyAndDispose(VerifyComparison);

    protected override void Dispose(bool disposing) {
        if (disposing) {
            _white?.Dispose();
            _white = null;
        }
        base.Dispose(disposing);
    }

    private void VerifyHistogram() {
        PixelExtent extent = MetalFixtures.Extent(Size);
        Vector4 total = MetalFixtures.Read(Fixture.Frame.Write, Fixture.OutputExtent).Aggregate(Vector4.Zero, static (sum, bin) => sum + bin);
        DigestValidator.Require("Metal.Histogram.BinMass", total == new Vector4(extent.Width * extent.Height));
        Vector4 white = MetalFixtures.Read(ProceduralFixtures.Required(_white), MTLRegion.Create2D(0, 0, 1, 1))[0];
        DigestValidator.Require("Metal.White.FiniteAndPositive", float.IsFinite(white.X) && white.X > 0f);
    }

    private void VerifyComparison() {
        PixelExtent extent = MetalFixtures.Extent(Size);
        Vector4 totals = MetalFixtures.Read(Fixture.Frame.Write, MTLRegion.Create2D(0, extent.Height, 1, 1))[0];
        double count = 3d * extent.Width * extent.Height;
        double rmse = double.Sqrt(totals.X / count);
        double psnr = 10d * double.Log10(double.Max(1d, totals.Z) * double.Max(1d, totals.Z) / (rmse * rmse));
        DigestValidator.RequireFiniteInRange("Metal.Comparison.Rmse", rmse, 0.099d, 0.101d);
        DigestValidator.RequireFiniteInRange("Metal.Comparison.Psnr", psnr, 30d, 45d);
        DigestValidator.RequireFiniteInRange("Metal.Comparison.Nrmse", double.Sqrt(totals.X / totals.Y), 0.01d, 0.5d);
    }
}
