using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;

namespace Rasm.Imaging.Benchmarks.Color.Calibration;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ChartFitRegime {
    Measured = 0,
    RankDeficient = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Color")]
public class ChartFitBenchmarks {
    private static readonly Matrix4x4 s_camera = new(0.92f, 0.06f, 0.02f, 0f, 0.04f, 0.9f, 0.06f, 0f, 0.01f, 0.08f, 0.91f, 0f, 0f, 0f, 0f, 1f);
    private ChartSamples? _source;
    private ChartSamples? _target;
    private ulong _expected;

    [Params(24, 140)]
    public int Patches { get; init; }

    [ParamsAllValues]
    public ChartFitRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        ColorChart chart = Patches switch {
            24 => ColorChart.ColorCheckerClassic,
            var count => ColorChart.Validated(14, count / 2, Drawn(count, seed: 341u, 0.03f, 0.9f)).ThrowIfFail(),
        };
        ChartSamples reference = ChartSamples.Reference(chart, Gamut.Acescg);
        Seq<Vector3> measured = Regime switch {
            ChartFitRegime.Measured => reference.Patches.Zip(Drawn(reference.Patches.Count, seed: 342u, -0.004f, 0.004f)).Map(static pair => Vector3.Transform(pair.Item1, s_camera) + pair.Item2),
            ChartFitRegime.RankDeficient => reference.Patches.Map(static patch => new Vector3(Vector3.Dot(patch, Vector3.One) / 3f)),
        };
        (_source, _target) = (ChartSamples.Validated(chart, Gamut.Acescg, measured.Strict()).ThrowIfFail(), reference);
        _expected = Digest();
    }

    [Benchmark]
    public Fin<ChartFit> Solve() => ChartFit.Solve(ProceduralFixtures.Required(_source), ProceduralFixtures.Required(_target));

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Solve), _expected, Digest());

    private ulong Digest() =>
        DigestValidator.RequireNonZeroDigest(nameof(Solve), Solve().Match(
            Succ: static fit => DigestValidator.HashSpan<Matrix4x4>([fit.Transform.Matrix]),
            Fail: static error => DigestValidator.HashSpan(error.Message.AsSpan())));

    private static Seq<Vector3> Drawn(int count, uint seed, float low, float high) =>
        toSeq(new DeterministicLcg(seed).Generate(count, (rng, _) => {
            (double x, DeterministicLcg drawn) = rng.NextRange(low, high);
            (double y, DeterministicLcg further) = drawn.NextRange(low, high);
            (double z, DeterministicLcg next) = further.NextRange(low, high);
            return (new Vector3((float)x, (float)y, (float)z), next);
        }).Items);
}
