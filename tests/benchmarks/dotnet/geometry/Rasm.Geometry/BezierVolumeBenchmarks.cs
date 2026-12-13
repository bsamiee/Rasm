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
        BezierVolume volume = BezierVolume.Validated(Degree, Degree, Degree, toSeq(new DeterministicLcg(23u).Generate(side * side * side, (rng, index) => {
            (double jitter, DeterministicLcg next) = rng.NextRange(-0.15d, 0.15d);
            return (new Vector3D<double>((index % side) + jitter, (index / side % side) - jitter, (index / (side * side)) + (jitter * 0.5d)), next);
        }).Items)).ThrowIfFail();
        _volume = volume;
        _queries = GeometryFixtures.Points(Queries, min: 0.05d, max: 0.95d, seed: 31u);
        DigestValidator.Require(Label, Enumerable.Range(0, 8).All(corner => {
            (int u, int v, int w) = (corner & 1, (corner >> 1) & 1, corner >> 2);
            return !(volume.At(new(u, v, w)) - volume.Controls[Degree * (u + (side * (v + (side * w))))]).IsNonZero;
        }));
        _expected = GeometryFixtures.Digest(Label, At());
    }

    [Benchmark(OperationsPerInvoke = Queries)]
    public double At()
        => _queries.Aggregate((Volume: ProceduralFixtures.Required(_volume), Total: 0d), static (state, query) => {
            Vector3D<double> point = state.Volume.At(query);
            return (state.Volume, state.Total + (point.X + point.Y + point.Z));
        }).Total;

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Label, _expected, GeometryFixtures.Digest(Label, At()));

    private string Label => string.Create(CultureInfo.InvariantCulture, $"BezierVolume.At degree {Degree}");
}
