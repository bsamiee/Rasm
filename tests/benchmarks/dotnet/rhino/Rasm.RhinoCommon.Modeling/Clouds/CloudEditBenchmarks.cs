using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Clouds;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Clouds;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Clouds")]
public class CloudEditBenchmarks : IDisposable {
    private PointCloud? _scan;
    private IO<Shapes<PointCloud>>? _estimate;
    private Shapes<PointCloud>? _oriented;
    private ulong _expected;

    [Params(4_096, 16_384, 65_536)]
    public int Points { get; init; }

    [Params(8, 24)]
    public int Neighbors { get; init; }

    [GlobalSetup]
    public void Prepare() {
        int columns = (int)double.Sqrt(Points);
        PointCloud scan = new([.. new DeterministicLcg(315u).Generate(Points, (rng, index) => {
            (Vector3d noise, DeterministicLcg next) = rng.NextVector(0.05d);
            double x = index % columns;
            double y = index / columns;
            return (new Point3d(x, y, 2d * double.Sin(x * 0.1d) + double.Cos(y * 0.15d)) + noise, next);
        }).Items]);
        _scan = scan;
        try {
            _estimate = new CloudEdit.Normals(Neighbors).Run(ModelingFixtures.Tolerances, scan);
            using Shapes<PointCloud> probe = RhinoBenchHost.Run(_estimate);
            _expected = Digest(probe);
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public Shapes<PointCloud> Normals() => _oriented = RhinoBenchHost.Run(DigestValidator.Required(_estimate));

    [IterationCleanup]
    public void Verify() {
        using Shapes<PointCloud> result = DigestValidator.Required(_oriented);
        _oriented = null;
        DigestValidator.RequireEqual(nameof(Normals), _expected, Digest(result));
    }

    [GlobalCleanup]
    public void Release() => Dispose();

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using PointCloud? scan = disposing ? Interlocked.Exchange(ref _scan, value: null) : null;
    }

    private ulong Digest(Shapes<PointCloud> result) {
        DigestValidator.Require(nameof(Normals), result.Values is [var cloud] && cloud.Count == Points && cloud.ContainsNormals);
        Vector3d[] normals = result.Values[0].GetNormals();
        int sign = double.Sign(normals[0].Z);
        DigestValidator.Require(nameof(Normals), sign is not 0
            && System.Array.TrueForAll(normals, normal => normal.IsUnitVector && double.Abs(normal.Z) > 0.9d && double.Sign(normal.Z) == sign));
        return DigestValidator.RequireNonZeroDigest(nameof(Normals), DigestValidator.HashSpan<Vector3d>(normals));
    }
}
