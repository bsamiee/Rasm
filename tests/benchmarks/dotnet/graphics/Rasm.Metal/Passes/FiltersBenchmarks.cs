using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FiltersCase(string Name, ImageFilter Filter) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "Filters")]
public class FiltersBenchmarks : FramePassBenchmarks {
    [ParamsAllValues]
    public Resolution Size { get; init; }

    [ParamsSource(nameof(Cases))]
    public FiltersCase Case { get; init; } = Cases().First();

    public static IEnumerable<FiltersCase> Cases()
        => [
            new("gaussian-3", new ImageFilter.Gaussian(3d, WrapMode.Clamp)),
            new("gaussian-24", new ImageFilter.Gaussian(24d, WrapMode.Clamp)),
            new("bloom-3", new ImageFilter.Bloom(3)),
            new("bloom-7", new ImageFilter.Bloom(7)),
            new("kuwahara-12", new ImageFilter.KuwaharaSectors(12d, 0.5d, 8f, 0.35f)),
            new("local-tone", new ImageFilter.LocalTone(0.35f, 0.25f, 0.4f, 64d, 2.5d, Gamut.Acescg)),
            new("bokeh-4", Bokeh(4d)),
            new("bokeh-16", Bokeh(16d)),
        ];

    [GlobalSetup]
    public void Prepare() => Start(new PixelPass.Filtered(new PixelPass.Frame(), Case.Filter), MetalFixtures.Plates(Size.Extent, [221u, 222u]));

    private static ImageFilter.BokehGather Bokeh(double radius)
        => new(Iris.Create(6, 0d, 0.2d, 0d, 1d), 0.05d, new PixelPass.Point(new PixelPass.Frame(), new ColorTransform.Affine(Matrix4x4.CreateScale((float)radius / 6f))), 1d, radius);
}
