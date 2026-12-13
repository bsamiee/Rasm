using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Bezier")]
public class BezierVolumeBenchmarks {
    private const int Queries = 4_096;
    private BezierVolume? _volume;
    private ImmutableArray<Vector3D<double>> _queries = [];
    private ulong _expected;

    [Params(3, 6)]
    public int Degree { get; init; }

    [GlobalSetup]
    public void Prepare() {
        int side = Degree + 1;
        _volume = BezierVolume.Validated(Degree, Degree, Degree, toSeq(new DeterministicLcg(23u).Generate(side * side * side, (rng, index) => {
            (double jitter, DeterministicLcg next) = rng.NextRange(-0.15d, 0.15d);
            return (new Vector3D<double>((index % side) + jitter, (index / side % side) - jitter, (index / (side * side)) + (jitter * 0.5d)), next);
        }).Items)).ThrowIfFail();
        _queries = GeometryFixtures.Points(Queries, min: 0.05d, max: 0.95d, seed: 31u);
        _expected = GeometryFixtures.Digest(Label, At());
    }

    [Benchmark(OperationsPerInvoke = Queries)]
    public double At() {
        BezierVolume volume = ProceduralFixtures.Required(_volume);
        double total = 0d;
        foreach (Vector3D<double> query in _queries.AsSpan()) {
            Vector3D<double> point = volume.At(query);
            total += point.X + point.Y + point.Z;
        }

        return total;
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Label, _expected, GeometryFixtures.Digest(Label, At()));

    private string Label => string.Create(CultureInfo.InvariantCulture, $"BezierVolume.At degree {Degree}");
}
