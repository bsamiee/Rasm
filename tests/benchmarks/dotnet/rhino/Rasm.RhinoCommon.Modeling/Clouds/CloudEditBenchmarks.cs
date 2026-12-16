using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Clouds;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Clouds;

[BenchmarkCategory("Clouds")]
public class CloudEditBenchmarks {
    private PointCloud? _scan;
    private IO<Shapes<PointCloud>>? _estimate;
    private Shapes<PointCloud>? _oriented;

    [Params(4_096, 16_384, 65_536)]
    public int Points { get; init; }

    [Params(8, 24)]
    public int Neighbors { get; init; }

    [GlobalSetup]
    public void Prepare() {
        int columns = (int)double.Sqrt(Points);
        _scan = new PointCloud(new DeterministicLcg(315u).Generate(Points, (rng, index) => {
            (Vector3d noise, DeterministicLcg next) = rng.NextVector(0.05d);
            double x = index % columns;
            double y = index / columns;
            return (new Point3d(x, y, 2d * double.Sin(x * 0.1d) + double.Cos(y * 0.15d)) + noise, next);
        }).Items);
        _estimate = new CloudEdit.Normals(Neighbors).Run(ModelingFixtures.Tolerances, _scan);
    }

    [Benchmark]
    public Shapes<PointCloud> Normals() => _oriented = RhinoBenchHost.Run(DigestValidator.Required(_estimate));

    [IterationCleanup]
    public void Verify() {
        using Shapes<PointCloud> result = DigestValidator.Required(_oriented);
        DigestValidator.Require(nameof(Normals), result.Values is [var cloud] && cloud.Count == Points && cloud.ContainsNormals
            && cloud.GetNormals().All(static normal => normal.IsUnitVector && double.Abs(normal.Z) > 0.9d));
    }

    [GlobalCleanup]
    public void Release() => _scan?.Dispose();
}
