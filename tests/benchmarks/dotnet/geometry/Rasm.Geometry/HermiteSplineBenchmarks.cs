using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Bezier")]
public class HermiteSplineBenchmarks {
    private const double Tension = 0.15d;
    private const double Continuity = -0.1d;
    private const double Bias = 0.05d;
    private Seq<Vector3D<double>> _stations = [];
    private ulong _expected;

    [Params(64, 512, 4_096)]
    public int Stations { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _stations = toSeq(new DeterministicLcg(11u).Generate(Stations, static (rng, index) => {
            double t = index * 0.12d;
            return rng.NextTriple(-0.02d, 0.02d, (dx, dy, dz) => new Vector3D<double>(t + dx, 2.5d * double.Sin(t) + dy, 1.5d * double.Cos(t * 0.5d) + dz));
        }).Items);
        HermiteSpline spline = InterpolateOpenPath();
        DigestValidator.Require(nameof(InterpolateOpenPath), spline.Spans.Count == Stations - 1
            && spline.Spans.Zip(_stations.Zip(_stations.Tail)).ForAll(static pair =>
                (pair.First.Start - pair.Second.First).Length() == 0d && (pair.First.End - pair.Second.Second).Length() == 0d));
        toSeq(Enumerable.Range(1, Stations - 2)).Iter(index => {
            Vector3D<double> incoming = _stations[index] - _stations[index - 1];
            Vector3D<double> outgoing = _stations[index + 1] - _stations[index];
            Vector3D<double> expectedIn = 0.5d * (1d - Tension) * ((1d + Bias) * (1d - Continuity) * incoming + (1d - Bias) * (1d + Continuity) * outgoing);
            Vector3D<double> expectedOut = 0.5d * (1d - Tension) * ((1d + Bias) * (1d + Continuity) * incoming + (1d - Bias) * (1d - Continuity) * outgoing);
            Vector3D<double> actualIn = 3d * (spline.Spans[index - 1].End - spline.Spans[index - 1].EndControl);
            Vector3D<double> actualOut = 3d * (spline.Spans[index].StartControl - spline.Spans[index].Start);
            DigestValidator.RequireFiniteInRange(nameof(InterpolateOpenPath), (actualIn - expectedIn).Length(), 0d, 1e-11d);
            DigestValidator.RequireFiniteInRange(nameof(InterpolateOpenPath), (actualOut - expectedOut).Length(), 0d, 1e-11d);
        });
        _expected = Digest(spline);
    }

    [Benchmark]
    public HermiteSpline InterpolateOpenPath() => HermiteSpline.Tcb(_stations, tension: Tension, continuity: Continuity, bias: Bias).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(InterpolateOpenPath), _expected, Digest(InterpolateOpenPath()));

    private static ulong Digest(HermiteSpline spline)
        => DigestValidator.HashSpan<Vector3D<double>>([.. spline.Spans.Bind(static span => Seq(span.Start, span.StartControl, span.EndControl, span.End))]);
}
