using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Geometry.Curves;

namespace Rasm.Geometry.Benchmarks.Splines;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Splines")]
public class SplineBenchmarks {
    private const double Tension = 0.15d;
    private const double Continuity = -0.1d;
    private const double Bias = 0.05d;
    private Seq<Vector3D<double>> _stations = [];
    private ParametricCurve? _arcs;
    private Seq<double> _lengths = [];

    [Params(64, 512, 4_096)]
    public int Stations { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _stations = toSeq(new DeterministicLcg(11u).Generate(Stations, static (rng, index) => {
            double t = index * 0.12d;
            return rng.NextTriple(-0.02d, 0.02d, (dx, dy, dz) => new Vector3D<double>(t + dx, 2.5d * double.Sin(t) + dy, 1.5d * double.Cos(t * 0.5d) + dz));
        }).Items);
        ParametricCurve.Spline spline = Interpolate();
        DigestValidator.RequireEqual(nameof(Interpolate), 3 * (Stations - 1) + 1, spline.Net.Controls.Count);
        toSeq(Enumerable.Range(0, Stations)).Iter(index => DigestValidator.RequireFiniteInRange(nameof(Interpolate), (spline.Net[3 * index] - _stations[index]).Length(), 0d, 0d));
        toSeq(Enumerable.Range(1, Stations - 2)).Iter(index => {
            Vector3D<double> incoming = _stations[index] - _stations[index - 1];
            Vector3D<double> outgoing = _stations[index + 1] - _stations[index];
            Vector3D<double> expectedIn = 0.5d * (1d - Tension) * ((1d + Bias) * (1d - Continuity) * incoming + (1d - Bias) * (1d + Continuity) * outgoing);
            Vector3D<double> expectedOut = 0.5d * (1d - Tension) * ((1d + Bias) * (1d + Continuity) * incoming + (1d - Bias) * (1d - Continuity) * outgoing);
            Vector3D<double> actualIn = 3d * (spline.Net[3 * index] - spline.Net[3 * index - 1]);
            Vector3D<double> actualOut = 3d * (spline.Net[3 * index + 1] - spline.Net[3 * index]);
            DigestValidator.RequireFiniteInRange(nameof(Interpolate), (actualIn - expectedIn).Length(), 0d, 1e-11d);
            DigestValidator.RequireFiniteInRange(nameof(Interpolate), (actualOut - expectedOut).Length(), 0d, 1e-11d);
        });
        _arcs = ParametricCurve.Spline.Ellipse(default, new(1d, 0d, 0d), new(0d, 1d, 0d), ParameterSpan.Validated(0d, Stations * double.Pi / 2d).ThrowIfFail()).ThrowIfFail();
        _lengths = toSeq(Enumerable.Range(0, Stations)).Map(static station => (station + 1d / 3d) * double.Pi / 2d).Strict();
        Locate().Zip(_lengths).Iter(static pair => DigestValidator.RequireFiniteInRange(nameof(Locate),
            (pair.First.Position - new Vector3D<double>(double.Cos(pair.Second), double.Sin(pair.Second), 0d)).Length(), 0d, 1e-7d));
    }

    [Benchmark]
    public ParametricCurve.Spline Interpolate() => ParametricCurve.Spline.KochanekBartels(_stations, Tension, Continuity, Bias).ThrowIfFail();

    [Benchmark]
    public Seq<CurvePoint> Locate() => DigestValidator.Required(_arcs).AtLengths(_lengths).ThrowIfFail();
}
