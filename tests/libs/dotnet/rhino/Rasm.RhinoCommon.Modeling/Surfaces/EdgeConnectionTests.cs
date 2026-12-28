using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EdgeConnectionTests {
    [Fact]
    public async Task AConnectionNamesTheEdgeItCannotFollowAsAsked() {
        using Brep solid = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep();
        Assert.NotNull(solid);
        using PlaneSurface surface = new(new Plane(new Point3d(0, 0, 20), Vector3d.ZAxis), new Interval(0, 30), new Interval(0, 20));
        using Brep sheet = surface.ToBrep();
        Assert.NotNull(sheet);
        BoundaryCurve rim = new(sheet.Edges[0]);
        BoundaryCurve betweenTwoFaces = new(solid.Edges[0]);
        await Assert.AllAsync<(EdgeConnection Connection, BoundaryCurve Second, RhinoReason Reason)>([
            (new EdgeConnection.Blend(), betweenTwoFaces, RhinoReason.Mismatched),
            (new EdgeConnection.Match(), rim with { Continuity = BlendContinuity.G3 }, RhinoReason.Unsupported),
            (EdgeConnection.Join, rim with { Continuity = BlendContinuity.Tangency }, RhinoReason.Unsupported),
        ], async row => Assert.Equal(Some(1), (await Expect.FailReasonAsync(row.Connection.Run(ModelGrid.Model, (rim, row.Second)), row.Reason)).Index));
    }
}
