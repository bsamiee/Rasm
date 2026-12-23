using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SubDLoftTests {
    [Fact]
    public async Task ASubDSweepRefusesFrenetFrames() {
        using ArcCurve path = new(new Arc(Plane.WorldXY, 8d, double.Pi));
        using LineCurve profile = new(path.PointAtStart, path.PointAtStart + Vector3d.ZAxis);
        SubDLoft.OnRail sweep = new(new Rail(path) { Alignment = new Alignment.Frenet() });
        _ = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [profile]), RhinoReason.Unsupported);
    }
}
