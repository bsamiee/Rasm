using System.Collections.Generic;
using BenchmarkDotNet.Attributes;
using MathNet.Numerics;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AnalyticCurveCase(string Name, Func<Fin<AnalyticCurve>> Curve) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Curves")]
public class AnalyticCurveBenchmarks {
    private const int Samples = 1_024;
    private AnalyticCurve? _curve;
    private ImmutableArray<double> _parameters = [];
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public AnalyticCurveCase Case { get; init; } = Cases().First();

    public static IEnumerable<AnalyticCurveCase> Cases()
        => [
            new("cycloid", static () => AnalyticCurve.Trochoid.Validated(new Roll.Line(4), 1d, 1.25d).Map(static AnalyticCurve (curve) => curve)),
            new("epitrochoid", static () => AnalyticCurve.Trochoid.Validated(new Roll.Circle(13, 5, RollSide.Outside), 4d, 1.75d).Map(static AnalyticCurve (curve) => curve)),
            new("harmonic-8", static () => Harmonic(8)),
            new("harmonic-128", static () => Harmonic(128)),
            new("superformula", static () => AnalyticCurve.Superformula.Validated((7, 2), (0.45d, 1.8d, 1.35d), (1.2d, 0.9d)).Map(static AnalyticCurve (curve) => curve)),
            new("intrinsic-cubic", static () => ParameterSpan.Validated(0d, 6d).Bind(static length => AnalyticCurve.Intrinsic.Validated(new Polynomial(0.15d, -0.4d, 0.25d, -0.04d), length)).Map(static AnalyticCurve (curve) => curve)),
        ];

    [GlobalSetup]
    public void Prepare() {
        AnalyticCurve curve = Case.Curve().ThrowIfFail();
        _curve = curve;
        _parameters = [.. Generate.LinearSpaced(Samples, curve.Joins[0], curve.Joins[^1])];
        Vector3D<double> start = curve.Switch(
            trochoid: static arc => arc.Roll.Switch<Vector3D<double>>(
                line: _ => new(0d, arc.RollingRadius - arc.Arm, 0d),
                circle: roll => new(arc.RollingRadius * (roll.Fixed + (double)roll.Side.Sign * roll.Rolling) / roll.Rolling - roll.Side.Sign * arc.Arm, 0d, 0d)),
            harmonic: static wave => wave.Terms.Fold(default(Vector3D<double>), static (sum, term) => sum + term.Cosine),
            superformula: static shape => new(double.Pow(shape.Radii.A, shape.Exponents.N2 / shape.Exponents.N1), 0d, 0d),
            intrinsic: static _ => default);
        DigestValidator.RequireFiniteInRange(Case.Name, (curve.At(_parameters[0]) - start).Length(), 0d, 1e-10d);
        _expected = GeometryFixtures.Digest(Case.Name, At());
    }

    [Benchmark(OperationsPerInvoke = Samples)]
    public double At()
        => _parameters.Aggregate((Curve: ProceduralFixtures.Required(_curve), Total: 0d), static (state, t) => {
            Vector3D<double> point = state.Curve.At(t);
            return (state.Curve, state.Total + (point.X + point.Y + point.Z));
        }).Total;

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Case.Name, _expected, GeometryFixtures.Digest(Case.Name, At()));

    private static Fin<AnalyticCurve> Harmonic(int terms)
        => AnalyticCurve.Harmonic.Validated(toSeq(Range(1, terms)).Map(static k => new HarmonicTerm(k, new(1d / k, 0.5d / k, 0.25d / k), new(0.4d / k, -0.8d / k, 0.15d / k))))
            .Map(static AnalyticCurve (curve) => curve);
}
