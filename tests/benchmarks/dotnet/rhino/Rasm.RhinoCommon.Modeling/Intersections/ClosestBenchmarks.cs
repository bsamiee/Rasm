using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Intersections;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Intersections;

[BenchmarkCategory("Intersections")]
public class ClosestBenchmarks {
    private const int Queries = 1_024;
    private Mesh? _panel;
    private Point3d[] _points = [];
    private Func<Point3d, bool>? _hit;

    [Params(32, 64, 128, 256)]
    public int Divisions { get; init; }

    [ParamsAllValues]
    public bool Bounded { get; init; }

    [ParamsAllValues]
    public bool Shuffled { get; init; }

    [GlobalSetup]
    public void Prepare() {
        const double Clearance = 2d;
        Mesh panel = DeterministicFixtures.CreateGridMesh(Divisions, Divisions);
        _panel = panel;
        Option<double> limit = Bounded ? Some(Clearance) : None;
        (ImmutableArray<Point3d> points, DeterministicLcg next) = new DeterministicLcg(324u).Generate(Queries, static (rng, index) => {
            (double y, DeterministicLcg after) = rng.NextRange(48d, 52d);
            return (new Point3d((index + 0.5d) * 100d / Queries, y, int.IsEvenInteger(index) ? 1d : 3d), after);
        });
        _points = (Shuffled ? next.Shuffle<Point3d>(points.AsSpan()).Shuffled : points).ToArray();
        _hit = query => Closest.Foot(panel, query, limit).ThrowIfFail().IsSome;
        Validate();
    }

    [Benchmark(OperationsPerInvoke = Queries)]
    public int Foot() => _points.Count(DigestValidator.Required(_hit));

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
        } finally {
            _panel?.Dispose();
        }
    }

    private void Validate() => DigestValidator.RequireEqual(nameof(Foot), Bounded ? Queries / 2 : Queries, Foot());
}
