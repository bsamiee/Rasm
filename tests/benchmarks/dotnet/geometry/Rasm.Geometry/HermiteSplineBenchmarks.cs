using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum HermiteSplineRegime {
    Open = 0,
    Closed = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Bezier")]
public class HermiteSplineBenchmarks {
    private Seq<Vector3D<double>> _stations = [];
    private ulong _expected;

    [Params(1_024, 262_144)]
    public int Stations { get; init; }

    [ParamsAllValues]
    public HermiteSplineRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _stations = toSeq(new DeterministicLcg(11u).Generate(Stations, static (rng, index) => {
            (double jx, DeterministicLcg afterX) = rng.NextRange(-0.2d, 0.2d);
            (double jy, DeterministicLcg afterY) = afterX.NextRange(-0.2d, 0.2d);
            (double jz, DeterministicLcg next) = afterY.NextRange(-0.2d, 0.2d);
            double t = index * 0.12d;
            return (new Vector3D<double>(t + jx, (double.Sin(t) * 2.5d) + jy, (double.Cos(t * 0.5d) * 1.5d) + jz), next);
        }).Items);
        _expected = Digest(Tcb());
    }

    [Benchmark]
    public HermiteSpline Tcb() => HermiteSpline.Tcb(_stations, tension: 0.15d, continuity: -0.1d, bias: 0.05d, closed: Regime is HermiteSplineRegime.Closed).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Label, _expected, Digest(Tcb()));

    private string Label => string.Create(CultureInfo.InvariantCulture, $"HermiteSpline.Tcb {Stations} {Regime}");

    private ulong Digest(HermiteSpline spline) {
        bool closed = Regime is HermiteSplineRegime.Closed;
        DigestValidator.Require(Label, spline.Spans.Count == (closed ? Stations : Stations - 1)
            && !(spline.Spans[0].Start - _stations[0]).IsNonZero && !(spline.Spans[^1].End - _stations[closed ? 0 : Stations - 1]).IsNonZero);
        return DigestValidator.RequireNonZeroDigest(Label, DigestValidator.HashSpan([.. spline.Spans.Bind(static span => Seq(span.Start, span.StartControl, span.EndControl, span.End))]));
    }
}
