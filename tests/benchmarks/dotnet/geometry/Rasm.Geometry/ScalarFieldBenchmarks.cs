using BenchmarkDotNet.Attributes;
using MathNet.Numerics;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PrimitiveSpacing {
    Separated = 0,
    Overlapping = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Fields")]
public class ScalarFieldBenchmarks {
    private const int SamplesPerAxis = 16;
    private const int Samples = SamplesPerAxis * SamplesPerAxis * SamplesPerAxis;
    private ScalarField.Combined _field = new([], Combination.Union);
    private ImmutableArray<Vector3D<double>> _lattice = [];
    private ulong _expected;

    [Params(8, 64, 512)]
    public int Primitives { get; init; }

    [ParamsAllValues]
    public PrimitiveSpacing Spacing { get; init; }

    [GlobalSetup]
    public void Prepare() {
        int side = (int)double.Round(double.Cbrt(Primitives));
        double step = Spacing is PrimitiveSpacing.Separated ? 1.8d : 0.55d;
        Seq<ScalarField> shapes = toSeq(new DeterministicLcg(47u).Generate<ScalarField>(side * side * side, (rng, index) => {
            (Vector3D<double> center, DeterministicLcg drawn) = rng.NextTriple(-0.12d, 0.12d, (x, y, z) =>
                new Vector3D<double>(x + step * (index % side), y + step * (index / side % side), z + step * (index / (side * side))));
            (double size, DeterministicLcg next) = drawn.NextRange(0.44d, 0.67d);
            Vector3D<double> half = new(size, 0.8d * size, 0.9d * size);
            return (int.IsEvenInteger(index)
                ? ScalarField.Ball.Validated(center, size).ThrowIfFail()
                : new ScalarField.Box(Bounds.Validated(center - half, center + half).ThrowIfFail()), next);
        }).Items);

        _field = new(shapes, Combination.Union);
        double[] axis = Generate.LinearSpaced(SamplesPerAxis, -0.9d, step * (side - 1) + 0.9d);
        _lattice = [.. from x in axis from y in axis from z in axis select new Vector3D<double>(x, y, z)];
        toSeq(_lattice.Where(static (_, index) => index % 31 is 0)).Iter(query => {
            double reference = shapes.Min(shape => shape.Distance(query));
            DigestValidator.RequireFiniteInRange(nameof(SampleUnion), _field.Distance(query), reference - 1e-12d, reference + 1e-12d);
        });
        double total = SampleUnion();
        DigestValidator.RequireFiniteInRange(nameof(SampleUnion), total, double.MinValue, double.MaxValue);
        _expected = DigestValidator.HashSpan<double>([total]);
    }

    [Benchmark(OperationsPerInvoke = Samples)]
    public double SampleUnion() {
        double total = 0d;
        foreach (Vector3D<double> query in _lattice.AsSpan())
            total += _field.Distance(query);

        return total;
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(SampleUnion), _expected, DigestValidator.HashSpan<double>([SampleUnion()]));
}
