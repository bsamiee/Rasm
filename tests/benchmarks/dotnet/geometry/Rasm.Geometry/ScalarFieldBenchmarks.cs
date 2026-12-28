using BenchmarkDotNet.Attributes;
using MathNet.Numerics;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum PrimitiveSpacing {
    Separated = 0,
    Overlapping = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Fields")]
public class ScalarFieldBenchmarks {
    private const int SamplesPerAxis = 16;
    private const int Samples = SamplesPerAxis * SamplesPerAxis * SamplesPerAxis;
    private ScalarField? _field;
    private Seq<ScalarField> _shapes = [];
    private ImmutableArray<Vector3D<double>> _lattice = [];
    private readonly double[] _distances = new double[Samples];

    [Params(8, 64, 512)]
    public int Primitives { get; init; }

    [ParamsAllValues]
    public PrimitiveSpacing Spacing { get; init; }

    [GlobalSetup]
    public void Prepare() {
        int side = (int)double.Round(double.Cbrt(Primitives), MidpointRounding.ToEven);
        double step = Spacing switch {
            PrimitiveSpacing.Separated => 1.8d,
            PrimitiveSpacing.Overlapping => 0.55d,
        };
        _shapes = toSeq(new DeterministicLcg(47u).Generate<ScalarField>(side * side * side, (rng, index) => {
            (Vector3D<double> center, DeterministicLcg drawn) = rng.NextTriple(-0.12d, 0.12d, (x, y, z) =>
                new Vector3D<double>(x + step * (index % side), y + step * (index / side % side), z + step * (index / (side * side))));
            (double size, DeterministicLcg next) = drawn.NextRange(0.44d, 0.67d);
            Vector3D<double> half = new(size, 0.8d * size, 0.9d * size);
            return (int.IsEvenInteger(index)
                ? ScalarField.Sphere.Validated(center, size).ThrowIfFail()
                : new ScalarField.Box(Bounds.Validated(center - half, center + half).ThrowIfFail()), next);
        }).Items);
        _field = ScalarField.Combined.Validated(_shapes, Combination.Union).ThrowIfFail();
        double[] axis = Generate.LinearSpaced(SamplesPerAxis, -0.9d, step * (side - 1) + 0.9d);
        _lattice = [.. from x in axis from y in axis from z in axis select new Vector3D<double>(x, y, z)];
    }

    [Benchmark(OperationsPerInvoke = Samples)]
    public ReadOnlyMemory<double> Sample() {
        DigestValidator.Required(_field).Sample(_lattice.AsMemory(), _distances).ThrowIfFail();
        return _distances;
    }

    [GlobalCleanup]
    public void CompareNearestShape() {
        ReadOnlyMemory<double> distances = Sample();
        toSeq(Enumerable.Range(0, Samples).Where(static index => index % 31 is 0)).Iter(index => {
            double reference = _shapes.Min(shape => shape.Distance(_lattice[index]));
            DigestValidator.RequireFiniteInRange(nameof(Sample), distances.Span[index], reference - 1e-12d, reference + 1e-12d);
        });
    }
}
