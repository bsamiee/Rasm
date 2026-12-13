using System.Collections.Generic;
using BenchmarkDotNet.Attributes;
using MathNet.Numerics;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ScalarFieldCase(string Name, Func<(ScalarField Field, ImmutableArray<(Vector3D<double> Point, double Distance)> Samples)> Create) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Fields")]
public class ScalarFieldBenchmarks {
    private const int Side = 16;
    private const int Queries = Side * Side * Side;
    private ScalarField? _field;
    private ImmutableArray<Vector3D<double>> _lattice = [];
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public ScalarFieldCase Case { get; init; } = Cases().First();

    public static IEnumerable<ScalarFieldCase> Cases() => [
        new("level-gyroid", static () => (
            new ScalarField.Level(static p => (DScalar3<double>.Sin(p.X) * DScalar3<double>.Cos(p.Y)) + (DScalar3<double>.Sin(p.Y) * DScalar3<double>.Cos(p.Z)) + (DScalar3<double>.Sin(p.Z) * DScalar3<double>.Cos(p.X))),
            [(default, 0d), (new(double.Pi / 6d, 0d, 0d), 1d / double.Sqrt(10d)), (new(-double.Pi / 2d, 0d, 0d), -1d)])),
        new("union-8", static () => Union(8)),
        new("union-512", static () => Union(512)),
        new("moved-shell", MovedShell),
    ];

    [GlobalSetup]
    public void Prepare() {
        double[] axis = Generate.LinearSpaced(Side, -4d, 4d);
        (ScalarField field, ImmutableArray<(Vector3D<double> Point, double Distance)> samples) = Case.Create();
        _field = field;
        _lattice = [.. from x in axis from y in axis from z in axis select new Vector3D<double>(x, y, z)];
        toSeq(samples).Iter(sample =>
            DigestValidator.RequireFiniteInRange(Case.Name, field.Distance(sample.Point), sample.Distance - 1e-12d, sample.Distance + 1e-12d));
        _expected = GeometryFixtures.Digest(Case.Name, _lattice.Aggregate(0d, (total, point) => total + field.Distance(point)));
        Verify();
    }

    [Benchmark(OperationsPerInvoke = Queries)]
    public double Distance() {
        ScalarField field = ProceduralFixtures.Required(_field);
        double total = 0d;
        foreach (Vector3D<double> query in _lattice.AsSpan())
            total += field.Distance(query);
        return total;
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Case.Name, _expected, GeometryFixtures.Digest(Case.Name, Distance()));

    private static (ScalarField Field, ImmutableArray<(Vector3D<double> Point, double Distance)> Samples) Union(int operands) {
        Vector3D<double> half = new(0.6d, 0.4d, 0.5d);
        Vector3D<double> outside = new(4d, 4d, 4d);
        Seq<(ScalarField Field, double Outside)> fields = toSeq(
            from item in GeometryFixtures.Points(operands, min: -3d, max: 3d, seed: 47u).Index()
            let center = item.Item
            let radius = 0.5d + (item.Index % 5 * 0.15d)
            select item.Index % 2 is 0
                ? ((ScalarField)ScalarField.Ball.Validated(center, radius).ThrowIfFail(), (outside - center).Length() - radius)
                : (new ScalarField.Box(Bounds.Validated(center - half, center + half).ThrowIfFail()), (outside - (center + half)).Length())).Strict();
        Seq<ScalarField> operandsInOrder = fields.Map(static operand => operand.Field).Strict();
        ScalarField.Ball largest = ProceduralFixtures.Required(operandsInOrder.OfType<ScalarField.Ball>().MaxBy(static ball => ball.Radius));
        return (new ScalarField.Combined(operandsInOrder, Combination.Union),
            [(largest.Center, -largest.Radius), (outside, fields.Min(static operand => operand.Outside))]);
    }

    private static (ScalarField Field, ImmutableArray<(Vector3D<double> Point, double Distance)> Samples) MovedShell() {
        const double Radius = 2.5d;
        const double Blend = 0.35d;
        const double Thickness = 0.25d;
        Vector3D<double> normal = new(0.2d, 0.1d, 1d);
        Vector3D<double> cut = new(0d, 0d, 1.2d);
        Vector3D<double> extent = new(2d, 2d, 2d);
        ScalarField shell = new ScalarField.Shell(
            new ScalarField.Difference(
                ScalarField.Blend.Validated(ScalarField.Ball.Validated(default, Radius).ThrowIfFail(), new ScalarField.Box(Bounds.Validated(-extent, extent).ThrowIfFail()), Blend).ThrowIfFail(),
                ScalarField.HalfSpace.Validated(cut, normal).ThrowIfFail()),
            ScalarField.Uniform.Validated(Thickness).ThrowIfFail());
        AffineMap map = AffineMap.Validated(new(1.1d, 0.1d, 0d), new(-0.1d, 1.1d, 0d), new(0d, 0d, 1.1d), new(0.25d, -0.3d, 0.15d)).ThrowIfFail();
        double scale = double.Cbrt(map.X.Dot(map.Y.Cross(map.Z)));
        const double HalfThickness = Thickness / 2d;
        return (ScalarField.Moved.Of(shell, map, 0.25d).ThrowIfFail(), [
            (map.Translation, scale * ((cut.Z / normal.Length()) - HalfThickness)),
            (map.Apply(new(0d, 0d, Radius)), -scale * HalfThickness),
            (map.Apply(new(double.Sqrt((Radius * Radius) - (extent.Z * extent.Z)), 0d, extent.Z)), scale * ((Blend / 4d) - HalfThickness)),
        ]);
    }
}
