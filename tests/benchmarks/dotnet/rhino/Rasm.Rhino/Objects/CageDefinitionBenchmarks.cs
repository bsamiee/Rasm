using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Rhino.Objects;
using Rhino.DocObjects;

namespace Rasm.Rhino.Benchmarks.Objects;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Objects", "macOS")]
[SupportedOSPlatform("macos")]
public class CageDefinitionBenchmarks {
    private static readonly Seq<Point3d> s_corners = [
        new(0d, 0d, 0d), new(10d, 0d, 0d), new(10d, 10d, 0d), new(0d, 10d, 0d),
        new(0d, 0d, 10d), new(10d, 0d, 10d), new(10d, 10d, 10d), new(0d, 10d, 10d),
    ];
    private EnvIO? _scope;
    private CageDefinition? _cage;

    [Params(4, 16)]
    public int PointsPerAxis { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run(Grasshopper2BenchPlugIn.BindNativeSession().OnUiThread().Scoped(_scope));
        CageDirection direction = new(Order: 4, PointCount: PointsPerAxis);
        _cage = new CageDefinition(s_corners, direction, direction, direction);
        _ = Checked();
    }

    [Benchmark]
    public ObjectType ToMorphControl() {
        using MorphControl control = RhinoBenchHost.Run(ProceduralFixtures.Required(_cage).ToMorphControl([]));
        return control.ObjectType;
    }

    [GlobalCleanup]
    public void Verify() {
        try {
            _ = Checked();
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => _scope?.Dispose());
        }
    }

    private Unit Checked() {
        using MorphControl control = RhinoBenchHost.Run(ProceduralFixtures.Required(_cage).ToMorphControl([]));
        CageDefinition read = RhinoBenchHost.Run(CageDefinition.Read(control));
        DigestValidator.RequireEqual($"cage-{PointsPerAxis}", PointsPerAxis * PointsPerAxis * PointsPerAxis, read.Points.Count);
        DigestValidator.RequireEqual($"cage-{PointsPerAxis}-axis", PointsPerAxis, read.R.PointCount);
        return unit;
    }
}
