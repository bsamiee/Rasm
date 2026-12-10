using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum GraphWorkload {
    Hd5 = 0,
    Hd40 = 1,
    UltraHd40 = 2,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "PassGraph")]
public class PassGraphBenchmarks : MetalFixtureBenchmarks {
    private ulong _allocatedBefore;

    [ParamsAllValues]
    public GraphWorkload Workload { get; init; }

    [GlobalSetup(Target = nameof(EncodeAndRunDag))]
    public void PrepareDag() {
        (PixelExtent extent, int stages) = Regime();
        Prepare(new(extent, BuildChain(stages, new PixelPass.Frame()), seed: 201u));
    }

    [GlobalSetup(Target = nameof(ReuseCachedTextures))]
    public void PrepareCache() {
        (PixelExtent extent, int stages) = Regime();
        Vector4[] pixels = ProceduralFixtures.CreateHdrPlate(extent.Width, extent.Height, seed: 201u);
        Prepare(new(extent, extent, BuildChain(stages, MetalFixtures.DataPass(pixels, extent)), pixels));
        Fixture.Run();
        Fixture.Verify();
        _allocatedBefore = Fixture.Device.CurrentAllocatedSize;
    }

    [Benchmark]
    public MTLCommandBufferStatus EncodeAndRunDag() => Fixture.Run();

    [Benchmark]
    [BenchmarkCategory(NativeMemoryDiagnoser.StableFootprint)]
    public MTLCommandBufferStatus ReuseCachedTextures() => Fixture.Run();

    [GlobalCleanup(Target = nameof(EncodeAndRunDag))]
    public void CleanupDag() => VerifyAndDispose();

    [GlobalCleanup(Target = nameof(ReuseCachedTextures))]
    public void CleanupCache() => VerifyAndDispose(() =>
        DigestValidator.Require("Metal.TexturePool.NoResidentGrowth", Fixture.Device.CurrentAllocatedSize <= _allocatedBefore));

    private (PixelExtent Extent, int Stages) Regime() => Workload switch {
        GraphWorkload.Hd5 => (MetalFixtures.FullHd, 5),
        GraphWorkload.Hd40 => (MetalFixtures.FullHd, 40),
        GraphWorkload.UltraHd40 => (MetalFixtures.UltraHd, 40),

    };

    private static PixelPass BuildChain(int stages, PixelPass input) =>
        Enumerable.Range(0, stages).Aggregate(input, static (current, index) => {
            float gain = 1.0f + (index % 5 * 0.015f);
            ColorTransform step = (index % 3) switch {
                0 => new ColorTransform.Affine(Matrix4x4.CreateScale(gain, 1.0f / gain, 1.01f)),
                1 => new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(gain, 1f, 0.99f), new(0.002f), Vector3.One, 1.02f),
                _ => new ColorTransform.NegativeDesaturation(),
            };
            PixelPass color = new PixelPass.Point(current, step);
            return index % 10 is 9 ? new PixelPass.Filtered(color, new ImageFilter.Gaussian(1.25d, WrapMode.Clamp)) : color;
        });
}
