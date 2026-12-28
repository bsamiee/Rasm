using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EdgeConnectionTests {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ABlendSectionRequiresAFaceChoiceOnEitherSharedEdge(bool firstShared) {
        using Brep solid = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep();
        Assert.NotNull(solid);
        using PlaneSurface surface = new(new Plane(new Point3d(0, 0, 20), Vector3d.ZAxis), new Interval(0, 30), new Interval(0, 20));
        using Brep sheet = surface.ToBrep();
        Assert.NotNull(sheet);
        BoundaryCurve shared = new(solid.Edges[0]);
        BoundaryCurve naked = new(sheet.Edges[0]);
        (BoundaryCurve first, BoundaryCurve second) = firstShared ? (shared, naked) : (naked, shared);
        _ = await Expect.FailReasonAsync(new EdgeConnection.Blend().Section(first, first.Curve.Domain.Mid, second, second.Curve.Domain.Mid), RhinoReason.Mismatched);
    }

    [Theory]
    [InlineData(true, true)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(false, false)]
    public async Task ABlendRefusesUnknownContinuityOnEitherEdge(bool sectionOnly, bool firstEdge) {
        using PlaneSurface panel = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep sheet = panel.ToBrep();
        Assert.NotNull(sheet);
        const BlendContinuity Unknown = (BlendContinuity)int.MaxValue;
        BoundaryCurve first = new(sheet.Edges[0]) { Continuity = firstEdge ? Unknown : BlendContinuity.Position };
        BoundaryCurve second = new(sheet.Edges[2]) { Continuity = firstEdge ? BlendContinuity.Position : Unknown };
        Fault<RhinoReason> fault = await (sectionOnly
            ? Expect.FailReasonAsync(new EdgeConnection.Blend().Section(first, first.Curve.Domain.Mid, second, second.Curve.Domain.Mid), RhinoReason.Unsupported)
            : Expect.FailReasonAsync(new EdgeConnection.Blend().Run(ModelGrid.Model, (first, second)), RhinoReason.Unsupported));
        Assert.Equal(Unknown, Assert.IsType<BlendContinuity>(fault.Subject));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AMatchRefusesAContinuityRhinoCannotReachAtEitherEnd(bool atTarget) {
        using PlaneSurface panel = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep sheet = panel.ToBrep();
        Assert.NotNull(sheet);
        EdgeConnection.Match match = new() { OtherEnd = atTarget ? None : Some(BlendContinuity.G3) };
        BoundaryCurve target = new(sheet.Edges[2]) { Continuity = atTarget ? BlendContinuity.G3 : BlendContinuity.Position };
        _ = await Expect.FailReasonAsync(match.Run(ModelGrid.Model, (sheet.Edges[0], target)), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task AJoinNamesTheEdgeWhoseContinuityItCannotKeep() {
        using PlaneSurface left = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using PlaneSurface right = new(Plane.WorldXY, new Interval(4, 8), new Interval(0, 3));
        using Brep first = left.ToBrep();
        Assert.NotNull(first);
        using Brep second = right.ToBrep();
        Assert.NotNull(second);
        BoundaryCurve smooth = new(second.Edges[3]) { Continuity = BlendContinuity.Tangency };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new EdgeConnection.Join().Run(ModelGrid.Model, (first.Edges[1], smooth)), RhinoReason.Unsupported);
        Assert.Equal(Some(1), fault.Index);
    }
}
