using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Clouds;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Clouds;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Clouds")]
public class CloudEditBenchmarks {
    private RhinoBenchHost.Scope? _scope;
    private ImmutableArray<Point3d> _points;
    private IO<Shapes<PointCloud>>? _estimate;
    private Shapes<PointCloud>? _oriented;
    private ulong _expected;

    [Params(4_096, 16_384, 65_536)]
    public int Points { get; init; }

    [Params(8, 24)]
    public int Neighbors { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        int columns = (int)double.Sqrt(Points);
        _points = new DeterministicLcg(315u).Generate(Points, (rng, index) => {
            (Vector3d noise, DeterministicLcg next) = rng.NextTriple(-1d, 1d,
                static (dx, dy, dz) => new Vector3d(dx * 0.05d, dy * 0.05d, dz * 0.05d));
            double x = index % columns;
            double y = index / columns;
            return (new Point3d(x, y, 2d * double.Sin(x * 0.1d) + double.Cos(y * 0.15d)) + noise, next);
        }).Items;
        _scope = RhinoBenchHost.OpenSession(use(() => new PointCloud(_points)), (scan, cancellation) => {
            _estimate = new CloudEdit.Normals(Neighbors).Run(ModelGrid.Model, scan);
            using Shapes<PointCloud> probe = RhinoBenchHost.Run(_estimate, cancellation);
            _expected = Digest(probe);
        }, Cancellation).Scope;
    }

    [Benchmark]
    public Shapes<PointCloud> Normals() => _oriented = DigestValidator.Required(_scope).Run(DigestValidator.Required(_estimate));

    [IterationCleanup]
    public void Verify() {
        using Shapes<PointCloud> result = DigestValidator.Required(Interlocked.Exchange(ref _oriented, value: null));
        DigestValidator.RequireEqual(nameof(Normals), _expected, Digest(result));
    }

    [GlobalCleanup]
    public void Release() {
        using Shapes<PointCloud>? remaining = Interlocked.Exchange(ref _oriented, value: null);
        RhinoBenchHost.CloseSession(ref _scope);
    }

    private ulong Digest(Shapes<PointCloud> result) {
        DigestValidator.Require(nameof(Normals), result.Values is [var cloud] && cloud.Count == Points && cloud.ContainsNormals);
        Vector3d[] normals = result.Values[0].GetNormals();
        int sign = double.Sign(normals[0].Z);
        Vector3d[] surface = [.. _points.Select(static point => new Vector3d(-0.2d * double.Cos(0.1d * point.X), 0.15d * double.Sin(0.15d * point.Y), 1d))
            .Select(static gradient => gradient / gradient.Length)];
        DigestValidator.Require(nameof(Normals), sign is not 0 && _points.AsSpan().SequenceEqual(result.Values[0].GetPoints())
            && System.Array.TrueForAll(normals, normal => normal.IsUnitVector && double.Sign(normal.Z) == sign)
            && Tracks(static normal => normal.X) && Tracks(static normal => normal.Y));

        return DigestValidator.RequireNonZeroDigest(nameof(Normals), DigestValidator.HashSpan(normals));

        bool Tracks(Func<Vector3d, double> axis)
            => normals.Zip(surface, (normal, expected) => double.Pow(sign * axis(normal) - axis(expected), 2d)).Sum()
                < surface.Sum(expected => axis(expected) * axis(expected));
    }
}
