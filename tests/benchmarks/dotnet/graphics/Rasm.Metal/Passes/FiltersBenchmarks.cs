using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FilterRegime {
    GaussianTiled,
    GaussianDirect,
    BloomPyramid,
    LocalToneGrid,
    BokehGather,
}

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("Filters")]
public class FiltersBenchmarks : FramePassBenchmarks {
    [ParamsAllValues]
    public FilterRegime Regime { get; init; }

    private protected override bool Approximate => Regime is FilterRegime.LocalToneGrid;

    private protected override Option<int> ExpectedStages => Regime is FilterRegime.BokehGather ? 3 : 2;

    private protected override PixelPass PassAt(int slot)
        => Regime switch {
            FilterRegime.GaussianTiled => new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Gaussian(4d, WrapMode.Clamp)),
            FilterRegime.GaussianDirect => new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Gaussian(24d, WrapMode.Clamp)),
            FilterRegime.BloomPyramid => new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Bloom(6)),
            FilterRegime.LocalToneGrid => new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.LocalTone(0.75f, 1.15f, 1.1f, 64d, 160d, Gamut.Acescg)),
            FilterRegime.BokehGather => Bokeh.Focal(
                new PixelPass.Frame(), Iris.Create(6, 0d, 0.2d, 0d, 1d), 0.05d, Extent,
                new DistanceField.Box(new Vector2(0.25f, 0.125f), 0.25f), FieldPlacement.Default.Frame(Extent), 0.25f, 2, new VaryingNumber(16f)).ThrowIfFail(),
        };

    [Benchmark]
    public MTLCommandBufferStatus Filter() => SubmitNextFrame();
}
