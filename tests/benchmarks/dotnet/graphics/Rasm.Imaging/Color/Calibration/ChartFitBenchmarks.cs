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
    private Option<ulong> _expected;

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
            ChartFitRegime.Measured => reference.Patches.Zip(Drawn(reference.Patches.Count, seed: 342u, -0.004f, 0.004f)).Map(static pair => Vector3.Transform(pair.First, s_camera) + pair.Second),
            ChartFitRegime.RankDeficient => reference.Patches.Map(static patch => new Vector3(Vector3.Dot(patch, Vector3.One) / 3f)),
        };
        (_source, _target) = (ChartSamples.Validated(chart, Gamut.Acescg, measured.Strict()).ThrowIfFail(), reference);
        _expected = Digest();
    }

    [Benchmark]
    public Fin<ChartFit> Solve() => ChartFit.Solve(ProceduralFixtures.Required(_source), ProceduralFixtures.Required(_target));

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Solve), _expected, Digest());

    private Option<ulong> Digest() => (Regime, Solve()) switch {
        (ChartFitRegime.Measured, Fin<ChartFit>.Succ { Value: var fit }) => Some(Calibrated(fit)),
        (ChartFitRegime.RankDeficient, Fin<ChartFit>.Fail { Error: { Count: 1 } error })
            when error.Filter<Fault<ImagingReason>>().Head is Fault<ImagingReason> { Subject: 1 } fault
                && fault.Reason.Exists(static reason => reason == ImagingReason.Degenerate) => None,
        var (regime, result) => throw new InvalidDataException($"Unexpected chart fit for {regime}: {result}."),
    };

    private ulong Calibrated(ChartFit fit) {
        Matrix4x4 inverse = Matrix4x4.Invert(s_camera, out Matrix4x4 known)
            ? known : throw new InvalidDataException("The fixture's camera transform must be invertible.");
        Seq<(Vector3 First, Vector3 Second)> pairs = ProceduralFixtures.Required(_source).Patches.Zip(ProceduralFixtures.Required(_target).Patches).Strict();
        double Residual(Matrix4x4 matrix) => pairs.Sum(pair => (double)Vector3.DistanceSquared(Vector3.Transform(pair.First, matrix), pair.Second));
        DigestValidator.RequireFiniteInRange(nameof(ChartFit.Transform), Residual(fit.Transform.Matrix), 0d, Residual(inverse));
        return DigestValidator.RequireNonZeroDigest(nameof(Solve), DigestValidator.HashSpan([fit.Transform.Matrix]));
    }

    private static Seq<Vector3> Drawn(int count, uint seed, float low, float high)
        => toSeq(new DeterministicLcg(seed).Generate(count, (rng, _) => {
            (double x, DeterministicLcg drawn) = rng.NextRange(low, high);
            (double y, DeterministicLcg further) = drawn.NextRange(low, high);
            (double z, DeterministicLcg next) = further.NextRange(low, high);
            return (new Vector3((float)x, (float)y, (float)z), next);
        }).Items);
}
