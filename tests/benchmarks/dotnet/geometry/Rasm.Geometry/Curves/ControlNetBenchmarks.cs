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

    public static IEnumerable<NetDegree> Degrees => [new(3, 3, 3), new(7, 7, 7), new(11, 3, 3), new(3, 3, 11)];

    private ControlNet? _net;
    private Seq<(int Degree, ParameterSpan Span)> _axes = [];
    private Seq<Vector256<double>> _coefficients = [];
    private ImmutableArray<Vector3D<double>> _parameters = [];
    private readonly Vector3D<double>[] _points = new Vector3D<double>[Samples];

    [ParamsSource(nameof(Degrees))]
    public NetDegree Degree { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (int u, int v, int w) = Degree;
        _net = ControlNet.Bezier([u, v, w], (
            from layer in toSeq(Enumerable.Range(0, w + 1))
            from row in toSeq(Enumerable.Range(0, v + 1))
            from column in toSeq(Enumerable.Range(0, u + 1))
            select Displaced(new(column / (double)u, row / (double)v, layer / (double)w))).Strict()).ThrowIfFail();
        Random random = new(31);
        _parameters = [.. Enumerable.Range(0, Samples).Select(_ => new Vector3D<double>(random.NextDouble(), random.NextDouble(), random.NextDouble()))];
        _axes = [(u, s_span), (v, s_span), (w, s_span)];
        int cells = (u + 1) * (v + 1) * (w + 1);
        _coefficients = toSeq(Enumerable.Range(0, cells)).Map(index => Vector256.Create(Drawn(), Drawn(), Drawn(), index is 0 ? 1d : 0d)).Strict();
        ControlNet raised = Power();
        toSeq(_parameters.Where(static (_, index) => index % 101 is 0)).Iter(unit => {
            Vector3D<double> at = new(s_span.At(unit.X), s_span.At(unit.Y), s_span.At(unit.Z));
            Vector256<double> reference = Enumerable.Range(0, cells).Aggregate(Vector256<double>.Zero, (sum, cell) => sum + _coefficients[cell]
                * (double.Pow(at.X, cell % (u + 1)) * double.Pow(at.Y, cell / (u + 1) % (v + 1)) * double.Pow(at.Z, cell / ((u + 1) * (v + 1)))));
            DigestValidator.RequireFiniteInRange(nameof(Power), (raised.At(at) - new Vector3D<double>(reference[0], reference[1], reference[2])).Length(), 0d, 1e-9d);
        });

        double Drawn() => double.Lerp(-0.08d, 0.08d, random.NextDouble());
    }

    [Benchmark(OperationsPerInvoke = Samples)]
    public ReadOnlyMemory<Vector3D<double>> Sample() {
        DigestValidator.Required(_net).Sample(_parameters.AsMemory(), _points).ThrowIfFail();
        return _points;
    }

    [Benchmark]
    public ControlNet Power() => ControlNet.Power(_axes, _coefficients).ThrowIfFail();

    private static Vector3D<double> Displaced(Vector3D<double> at)
        => new(18d * at.X + at.Y * at.Z, 9d * at.Y + 1.5d * at.X * at.Z, 6d * at.Z - 0.75d * at.X * at.Y);

    [GlobalCleanup]
    public void CompareDisplacement() {
        ReadOnlyMemory<Vector3D<double>> points = Sample();
        DigestValidator.RequireEqual(nameof(Sample), _parameters.Length, points.Length);
        DigestValidator.Require(nameof(Sample), _parameters.Index().All(pair => (points.Span[pair.Index] - Displaced(pair.Item)).Length() <= 1e-9d));
    }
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
        Random random = new(11);
        _stations = toSeq(Enumerable.Range(0, Stations)).Map(index => {
            double t = index * 0.12d;
            return new Vector3D<double>(t + Drawn(), 2.5d * double.Sin(t) + Drawn(), 1.5d * double.Cos(t * 0.5d) + Drawn());
        }).Strict();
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
        Seq<CurvePoint> located = Locate();
        DigestValidator.RequireEqual(nameof(Locate), Stations, located.Count);
        located.Zip(_lengths).Iter(static pair => DigestValidator.RequireFiniteInRange(nameof(Locate),
            (pair.First.Position - new Vector3D<double>(double.Cos(pair.Second), double.Sin(pair.Second), 0d)).Length(), 0d, 1e-7d));

        double Drawn() => double.Lerp(-0.02d, 0.02d, random.NextDouble());
    }

    [Benchmark]
    public ParametricCurve.Spline Interpolate() => ParametricCurve.Spline.KochanekBartels(_stations, Tension, Continuity, Bias).ThrowIfFail();

    [Benchmark]
    public Seq<CurvePoint> Locate() => DigestValidator.Required(_arcs).AtLengths(_lengths).ThrowIfFail();
}
