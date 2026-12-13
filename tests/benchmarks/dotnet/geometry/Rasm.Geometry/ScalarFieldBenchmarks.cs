using System.Collections.Generic;
using BenchmarkDotNet.Attributes;
using MathNet.Numerics;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ScalarFieldCase(string Name, Func<ScalarField> Field) {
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
        new("level-gyroid", static () => new ScalarField.Level(static p =>
            (DScalar3<double>.Sin(p.X) * DScalar3<double>.Cos(p.Y)) + (DScalar3<double>.Sin(p.Y) * DScalar3<double>.Cos(p.Z)) + (DScalar3<double>.Sin(p.Z) * DScalar3<double>.Cos(p.X)))),
        new("union-8", static () => Union(8)),
        new("union-512", static () => Union(512)),
        new("moved-shell", static () => ScalarField.Moved.Of(
            new ScalarField.Shell(
                new ScalarField.Difference(
                    ScalarField.Blend.Validated(ScalarField.Ball.Validated(new(0d, 0d, 0d), 2.5d).ThrowIfFail(), new ScalarField.Box(Bounds.Validated(new(-2d, -2d, -2d), new(2d, 2d, 2d)).ThrowIfFail()), 0.35d).ThrowIfFail(),
                    ScalarField.HalfSpace.Validated(new(0d, 0d, 1.2d), new(0.2d, 0.1d, 1d)).ThrowIfFail()),
                ScalarField.Uniform.Validated(0.25d).ThrowIfFail()),
            AffineMap.Validated(new(1.1d, 0.1d, 0d), new(-0.1d, 1.1d, 0d), new(0d, 0d, 1.1d), new(0.25d, -0.3d, 0.15d)).ThrowIfFail(),
            0.25d).ThrowIfFail()),
    ];

    [GlobalSetup]
    public void Prepare() {
        double[] axis = Generate.LinearSpaced(Side, -4d, 4d);
        _field = Case.Field();
        _lattice = [.. from x in axis from y in axis from z in axis select new Vector3D<double>(x, y, z)];
        _expected = GeometryFixtures.Digest(Case.Name, Distance());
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

    private static ScalarField.Combined Union(int operands) =>
        new(toSeq(GeometryFixtures.Points(operands, min: -3d, max: 3d, seed: 47u)).Map(static (center, index) => index % 2 is 0
            ? (ScalarField)ScalarField.Ball.Validated(center, 0.5d + (index % 5 * 0.15d)).ThrowIfFail()
            : new ScalarField.Box(Bounds.Validated(center - new Vector3D<double>(0.6d, 0.4d, 0.5d), center + new Vector3D<double>(0.6d, 0.4d, 0.5d)).ThrowIfFail())).Strict(), Combination.Union);
}
