using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum OpticalWorkload {
    GaussianHd3 = 0,
    GaussianHd24 = 1,
    Gaussian4k24 = 2,
    BloomHd3 = 3,
    BloomHd7 = 4,
    Bloom4k7 = 5,
    KuwaharaHd4 = 6,
    KuwaharaHd12 = 7,
    LocalToneHd = 8,
    LocalTone4k = 9,
    BokehHd4 = 10,
    BokehHd12 = 11,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "OpticalFilter")]
public class OpticalFilterBenchmarks : MetalFixtureBenchmarks {

    [ParamsAllValues]
    public OpticalWorkload Workload { get; init; }

    [GlobalSetup]
    public void PrepareGpu() {
        (PixelExtent Extent, ImageFilter Filter) workload = Workload switch {
            OpticalWorkload.GaussianHd3 => (MetalFixtures.FullHd, new ImageFilter.Gaussian(3d, WrapMode.Clamp)),
            OpticalWorkload.GaussianHd24 => (MetalFixtures.FullHd, new ImageFilter.Gaussian(24d, WrapMode.Clamp)),
            OpticalWorkload.Gaussian4k24 => (MetalFixtures.UltraHd, new ImageFilter.Gaussian(24d, WrapMode.Clamp)),
            OpticalWorkload.BloomHd3 => (MetalFixtures.FullHd, new ImageFilter.Bloom(3)),
            OpticalWorkload.BloomHd7 => (MetalFixtures.FullHd, new ImageFilter.Bloom(7)),
            OpticalWorkload.Bloom4k7 => (MetalFixtures.UltraHd, new ImageFilter.Bloom(7)),
            OpticalWorkload.KuwaharaHd4 => (MetalFixtures.FullHd, new ImageFilter.KuwaharaSectors(4d, 0.5d, 8f, 0.35f)),
            OpticalWorkload.KuwaharaHd12 => (MetalFixtures.FullHd, new ImageFilter.KuwaharaSectors(12d, 0.5d, 8f, 0.35f)),
            OpticalWorkload.LocalToneHd => (MetalFixtures.FullHd, new ImageFilter.LocalTone(0.35f, 0.25f, 0.4f, 64d, 2.5d, Gamut.Acescg)),
            OpticalWorkload.LocalTone4k => (MetalFixtures.UltraHd, new ImageFilter.LocalTone(0.35f, 0.25f, 0.4f, 64d, 2.5d, Gamut.Acescg)),
            OpticalWorkload.BokehHd4 => (MetalFixtures.FullHd, BokehFilter(4d)),
            OpticalWorkload.BokehHd12 => (MetalFixtures.FullHd, BokehFilter(12d)),

        };
        Prepare(new(workload.Extent, new PixelPass.Filtered(new PixelPass.Frame(), workload.Filter), seed: 221u));
    }

    [Benchmark]
    public MTLCommandBufferStatus EncodeAndRunFilter() => Fixture.Run();

    [GlobalCleanup]
    public void Cleanup() => VerifyAndDispose();

    private static ImageFilter.BokehGather BokehFilter(double radius) =>
        new(Iris.Create(6, 0d, 0.2d, 0d, 1d), 0.05d,
            new PixelPass.Point(new PixelPass.Frame(), new ColorTransform.Affine(System.Numerics.Matrix4x4.CreateScale((float)radius / 6f))),
            1d, radius);
}
