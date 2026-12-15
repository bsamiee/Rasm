using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Clouds;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Clouds;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Clouds")]
public class CloudBenchmarks : IDisposable {
    private readonly PointCloud _cloud = [];

    [Params(32, 128)]
    public int Side { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _cloud.AddRange(from x in Range(0, Side)
                        from y in Range(0, Side)
                        select new Point3d(x, y, 2d * Math.Sin(x * 0.31) + Math.Cos(y * 0.17)));
        Validate();
    }

    [Benchmark]
    public (int Count, bool HasNormals) Normals() {
        using Shapes<PointCloud> made = RhinoBenchHost.Run(new CloudEdit.Normals(12).Run(ModelingFixtures.Tolerances, _cloud));
        return (made.Values[0].Count, made.Values[0].ContainsNormals);
    }

    [Benchmark]
    public (int Above, int Below) Split() {
        using CloudHalves halves = RhinoBenchHost.Run(new CloudCut(Plane.WorldXY).Run(ModelingFixtures.Tolerances, _cloud));
        return (halves.Above.Map(static cloud => cloud.Count).IfNone(0), halves.Below.Map(static cloud => cloud.Count).IfNone(0));
    }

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

    protected virtual void Dispose(bool disposing) => _cloud.Dispose();

    private void Validate() {
        (int above, int below) = Split();
        DigestValidator.Require(nameof(Split), above > 0 && below > 0 && above + below == Side * Side);
        DigestValidator.Require(nameof(Normals), Normals() == (Side * Side, true));
    }
}
