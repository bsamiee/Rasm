using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Plotting;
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
    private const float Columns = 1_920f;
    private const int SpikeEvery = 997;
    private Samples? _samples;
    private PlotFrame? _frame;
    private AxisRange? _domain;
    private Seq<(int Start, int End)> _runs = [];
    private ulong _expected;

    [Params(100_000, 10_000_000)]
    public int Values { get; init; }

    [ParamsAllValues]
    public SamplesRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        ImmutableArray<float> steps = new DeterministicLcg(351u).Generate(Values, static (rng, _) => rng.NextSigned() switch { var (step, next) => ((float)step, next) }).Items;
        float[] values = Regime switch {
            SamplesRegime.Walk => [.. toSeq(steps).Scan(0f, static (sum, step) => sum + step).Tail],
            SamplesRegime.Spikes => [.. steps.Select(static (step, index) => index % SpikeEvery is 0 ? step * 1e3f : step * 0.05f)],
        };
        Samples samples = new(values);
        AxisRange domain = AxisRange.Validated(0f, Values - 1).ThrowIfFail();
        PlotFrame frame = new PlotPlane.Cartesian(new Axis.Linear(domain), new Axis.Linear(samples.Extent.IfNone(AxisRange.Unit))).In(SKRect.Create(Columns, 480f));
        (_samples, _domain, _frame) = (samples, domain, frame);
        _runs = samples.Runs(samples.Visible(frame, domain), None);
        _expected = Digest();
    }

    [Benchmark]
    public Seq<Seq<Vector2>> Decimated()
        => ProceduralFixtures.Required(_samples).Decimated(ProceduralFixtures.Required(_frame), ProceduralFixtures.Required(_domain), Columns, _runs).Map(static run => run.Strict()).Strict();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Decimated), _expected, Digest());

    private ulong Digest() => DigestValidator.RequireNonZeroDigest(nameof(Decimated), DigestValidator.HashSpan([.. Decimated().Bind(static run => run)]));
}
