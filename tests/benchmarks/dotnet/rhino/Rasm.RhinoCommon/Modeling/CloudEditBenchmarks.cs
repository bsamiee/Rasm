using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling;

namespace Rasm.RhinoCommon.Benchmarks.Modeling;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Clouds")]
public class CloudEditBenchmarks : GeometryBenchmark<PointCloud> {
    private ImmutableArray<Point3d> _points;
    private ulong _expected;

    [Params(4_096, 16_384, 65_536)]
    public int Points { get; init; }

    [Params(8, 24)]
    public int Neighbors { get; init; }

    [GlobalSetup]
    public void Prepare() {
        int columns = (int)double.Sqrt(Points);
        Random random = new(315);
        _points = [.. Enumerable.Range(0, Points).Select(index => {
            double x = index % columns;
            double y = index / columns;
            return new Point3d(x + Drawn(), y + Drawn(), 2d * double.Sin(x * 0.1d) + double.Cos(y * 0.15d) + Drawn());
        })];
        PrepareWork(use(() => new PointCloud(_points)).Map(scan => new CloudEdit.Normals(Neighbors).Run<PointCloud>(ModelGrid.Model, scan)),
            probe => _expected = Digest(probe));

        double Drawn() => double.Lerp(-0.05d, 0.05d, random.NextDouble());
    }

    [Benchmark]
    public PointCloud Normals() => Measure();

    private ulong Digest(PointCloud result) {
        DigestValidator.Require(nameof(Normals), result.Count == Points && result.ContainsNormals);
        Vector3d[] normals = result.GetNormals();
        int sign = double.Sign(normals[0].Z);
        Vector3d[] surface = [.. _points.Select(static point => new Vector3d(-0.2d * double.Cos(0.1d * point.X), 0.15d * double.Sin(0.15d * point.Y), 1d))
            .Select(static gradient => gradient / gradient.Length)];
        DigestValidator.Require(nameof(Normals), sign is not 0 && _points.AsSpan().SequenceEqual(result.GetPoints())
            && System.Array.TrueForAll(normals, normal => normal.IsUnitVector && double.Sign(normal.Z) == sign)
            && Tracks(static normal => normal.X) && Tracks(static normal => normal.Y));

        return DigestValidator.HashSpan(normals);

        bool Tracks(Func<Vector3d, double> axis)
            => normals.Zip(surface, (normal, expected) => double.Pow(sign * axis(normal) - axis(expected), 2d)).Sum()
                < surface.Sum(expected => axis(expected) * axis(expected));
    }

    private protected override void Validate(PointCloud result)
        => DigestValidator.RequireEqual(nameof(Normals), _expected, Digest(result));
}
