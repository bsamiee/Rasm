using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Benchmarks.Mounting;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Benchmarks.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SamplesRegime {
    Walk = 0,
    Spikes = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Plotting")]
public class SamplesBenchmarks {
    private Mount? _mount;
    private ulong _expected;

    [Params(100_000, 10_000_000)]
    public int Values { get; init; }

    [ParamsAllValues]
    public SamplesRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        ImmutableArray<float> steps = new DeterministicLcg(351u).Generate(Values, static (rng, _) => {
            (double step, DeterministicLcg next) = rng.NextSigned();
            return ((float)step, next);
        }).Items;
        float[] values = Regime switch {
            SamplesRegime.Walk => [.. toSeq(steps).Scan(0f, static (sum, step) => sum + step).Tail],
            SamplesRegime.Spikes => [.. steps.Select(static (step, index) => index % 997 is 0 ? step * 1e3f : step * 0.05f)],
        };
        Samples samples = new(values);
        AxisRange domain = AxisRange.Validated(0f, Values - 1).ThrowIfFail();
        PlotPlane plane = new PlotPlane.Cartesian(new Axis.Linear(domain), new Axis.Linear(samples.Extent.IfNone(AxisRange.Unit)));
        _mount = MountFixtures.Mounted(new Stage(SKRect.Create(1_920f, 480f), 1f), MountFixtures.Solved(MountFixtures.Appearance(MountFixtures.English)),
            new View.Plotted(plane, new Pinned(plane.Center, new View.Mark(new Figure.Curve(domain, samples)) { Style = new Look(StyleRole.Series) })).Grown()).Next;
        _expected = Digest();
    }

    [Benchmark]
    public SKRect Picture() {
        using SKPicture picture = Capture.Picture(MountFixtures.Format).Run(MountFixtures.Composed(ProceduralFixtures.Required(_mount)), 1f).Run();
        return picture.CullRect;
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Picture), _expected, Digest());

    private ulong Digest() {
        DigestValidator.Require(nameof(Picture), !Picture().IsEmpty);
        using SKPicture picture = Capture.Picture(MountFixtures.Format).Run(MountFixtures.Composed(ProceduralFixtures.Required(_mount)), 1f).Run();
        using SKData data = picture.Serialize();
        return DigestValidator.RequireNonZeroDigest(nameof(Picture), DigestValidator.HashSpan(data.AsSpan()));
    }
}
