using System.Collections.Generic;
using System.Globalization;
using System.Runtime.Intrinsics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Geometry.Curves;

namespace Rasm.Geometry.Benchmarks.Curves;

// --- [FIXTURES] ------------------------------------------------------------------------

public readonly record struct NetDegree(int U, int V, int W) {
    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{U}x{V}x{W}");
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Splines")]
public class ControlNetBenchmarks {
    private const int Samples = 1_024;
    private static readonly ParameterSpan s_span = ParameterSpan.Validated(0.1d, 0.9d).ThrowIfFail();
    private ControlNet? _net;
    private Seq<(int Degree, ParameterSpan Span)> _axes = [];
    private Seq<Vector256<double>> _coefficients = [];
    private ImmutableArray<Vector3D<double>> _parameters = [];
    private readonly Vector3D<double>[] _points = new Vector3D<double>[Samples];

    [ParamsSource(nameof(Degrees))]
    public NetDegree Degree { get; init; }

    public static IEnumerable<NetDegree> Degrees => [new(3, 3, 3), new(7, 7, 7), new(11, 3, 3), new(3, 3, 11)];

    [GlobalSetup]
    public void Prepare() {
        (int u, int v, int w) = Degree;
        _net = ControlNet.Bezier([u, v, w], (
            from layer in toSeq(Enumerable.Range(0, w + 1))
            from row in toSeq(Enumerable.Range(0, v + 1))
            from column in toSeq(Enumerable.Range(0, u + 1))
            select Displaced(new(column / (double)u, row / (double)v, layer / (double)w))).Strict()).ThrowIfFail();
        _parameters = new DeterministicLcg(31u).Generate(Samples,
            static (rng, _) => rng.NextTriple(0d, 1d, static (x, y, z) => new Vector3D<double>(x, y, z))).Items;
        _axes = [(u, s_span), (v, s_span), (w, s_span)];
        int cells = (u + 1) * (v + 1) * (w + 1);
        _coefficients = toSeq(new DeterministicLcg(53u).Generate(cells, static (rng, index) => {
            (Vector3D<double> drawn, DeterministicLcg next) = rng.NextTriple(-0.08d, 0.08d, static (x, y, z) => new Vector3D<double>(x, y, z));
            return (Vector256.Create(drawn.X, drawn.Y, drawn.Z, index is 0 ? 1d : 0d), next);
        }).Items);
        ControlNet raised = Power();
        toSeq(_parameters.Where(static (_, index) => index % 101 is 0)).Iter(unit => {
            Vector3D<double> at = new(s_span.At(unit.X), s_span.At(unit.Y), s_span.At(unit.Z));
            Vector256<double> reference = Enumerable.Range(0, cells).Aggregate(Vector256<double>.Zero, (sum, cell) => sum + _coefficients[cell]
                * (double.Pow(at.X, cell % (u + 1)) * double.Pow(at.Y, cell / (u + 1) % (v + 1)) * double.Pow(at.Z, cell / ((u + 1) * (v + 1)))));
            DigestValidator.RequireFiniteInRange(nameof(Power), (raised.At(at) - new Vector3D<double>(reference[0], reference[1], reference[2])).Length(), 0d, 1e-9d);
        });
    }

    [Benchmark(OperationsPerInvoke = Samples)]
    public ReadOnlyMemory<Vector3D<double>> Sample() {
        DigestValidator.Required(_net).Sample(_parameters.AsMemory(), _points).ThrowIfFail();
        return _points;
    }

    [Benchmark]
    public ControlNet Power() => ControlNet.Power(_axes, _coefficients).ThrowIfFail();

    [GlobalCleanup]
    public void CompareDisplacement() {
        ReadOnlyMemory<Vector3D<double>> points = Sample();
        DigestValidator.Require(nameof(Sample), _parameters.Zip(points.ToArray()).All(static pair => (pair.Second - Displaced(pair.First)).Length() <= 1e-9d));
    }

    private static Vector3D<double> Displaced(Vector3D<double> at)
        => new(18d * at.X + at.Y * at.Z, 9d * at.Y + 1.5d * at.X * at.Z, 6d * at.Z - 0.75d * at.X * at.Y);
}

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
