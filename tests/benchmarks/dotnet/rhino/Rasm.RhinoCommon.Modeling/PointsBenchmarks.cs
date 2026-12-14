using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.RhinoCommon.Modeling.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Points")]
public class PointsBenchmarks : IDisposable {
    private PointCloud? _cloud;

    [Params(32, 128)]
    public int Side { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _cloud = new PointCloud(from x in Range(0, Side)
                                from y in Range(0, Side)
                                select new Point3d(x, y, (2d * Math.Sin(x * 0.31)) + Math.Cos(y * 0.17)));
        Validate();
    }

    [Benchmark]
    public (int Count, bool HasNormals) Normals() => RhinoBenchHost.Run(Points.Normals(ProceduralFixtures.Required(_cloud), 12)
        .Map(static cloud => (cloud.Count, cloud.ContainsNormals)).Bracket());

    [Benchmark]
    public (int Above, int Below) Split() => RhinoBenchHost.Run(Points.Split(ProceduralFixtures.Required(_cloud), Plane.WorldXY)
        .Map(static clouds => (clouds.Above.Count, clouds.Below.Count)).Bracket());

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) => Interlocked.Exchange(ref _cloud, value: null)?.Dispose();

    private void Validate() {
        (int above, int below) = Split();
        DigestValidator.Require(nameof(Split), above > 0 && below > 0 && above + below == Side * Side);
        DigestValidator.Require(nameof(Normals), Normals() == (Side * Side, true));
    }
}
