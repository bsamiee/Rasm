using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EdgeConnectionTests {
    private static async Task<Fault<RhinoReason>> RefusedAsync(EdgeConnection connection, RhinoReason reason) {
        using PlaneSurface panel = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep sheet = panel.ToBrep();
        Assert.NotNull(sheet);
        return await Expect.FailReasonAsync(connection.Run(ModelGrid.Model, (sheet.Edges[0], sheet.Edges[2])), reason);
    }

    // --- [BLENDING]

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
    [InlineData(0d)]
    [InlineData(double.NaN)]
    public async Task APlanarBlendRequiresAFiniteNonzeroDirection(double x)
        => _ = await RefusedAsync(new EdgeConnection.Blend { PlanarSections = Some(new Vector3d(x, 0d, 0d)) }, RhinoReason.Invalid);

    [Theory]
    [InlineData(true, true)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(false, false)]
    public async Task ABlendRefusesAnIntervalThatExtendsBeyondEitherEdge(bool firstEdge, bool belowStart) {
        using PlaneSurface lower = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using PlaneSurface upper = new(new Plane(new Point3d(0, 0, 5), Vector3d.ZAxis), new Interval(0, 4), new Interval(0, 3));
        using Brep firstFace = lower.ToBrep();
        Assert.NotNull(firstFace);
        using Brep secondFace = upper.ToBrep();
        Assert.NotNull(secondFace);
        BoundaryCurve first = new(firstFace.Edges[0]);
        BoundaryCurve second = new(secondFace.Edges[0]);
        Interval domain = (firstEdge ? first : second).Curve.Domain;
        Interval outside = belowStart ? new(domain.T0 - domain.Length, domain.Mid) : new(domain.Mid, domain.T1 + domain.Length);
        (BoundaryCurve, BoundaryCurve) selected = firstEdge ? (first with { Domain = Some(outside) }, second) : (first, second with { Domain = Some(outside) });
        _ = await Expect.FailReasonAsync(new EdgeConnection.Blend().Run(ModelGrid.Model, selected), RhinoReason.OutOfRange);
    }

    // --- [MATCHING]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task UnsupportedMatchContinuityIsRefusedAtEitherEnd(bool atTarget) {
        using PlaneSurface panel = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep sheet = panel.ToBrep();
        Assert.NotNull(sheet);
        EdgeConnection.Match match = new() { OtherEnd = atTarget ? None : Some(BlendContinuity.G3) };
        BoundaryCurve target = new(sheet.Edges[2]) { Continuity = atTarget ? BlendContinuity.G3 : BlendContinuity.Position };
        _ = await Expect.FailReasonAsync(match.Run(ModelGrid.Model, (sheet.Edges[0], target)), RhinoReason.Unsupported);
    }

    [Theory]
    [InlineData(-double.Epsilon)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task CurvatureRefinementRequiresAFiniteNonnegativeTolerance(double tolerance)
        => _ = await RefusedAsync(new EdgeConnection.Match { RefineCurvature = Some(tolerance) }, RhinoReason.OutOfRange);

    [Fact]
    public async Task MatchingAnEdgeRefusesAnUnknownIsocurvePreservationMode() {
        const PreserveIsoCurveMethod Unknown = (PreserveIsoCurveMethod)int.MaxValue;
        Fault<RhinoReason> fault = await RefusedAsync(new EdgeConnection.Match { PreserveIso = Unknown }, RhinoReason.Unsupported);
        Assert.Equal(Unknown, Assert.IsType<PreserveIsoCurveMethod>(fault.Subject));
    }

    // --- [JOINING]

    [Theory]
    [InlineData(-double.Epsilon)]
    [InlineData(1.0000000000000002d)]
    [InlineData(double.NaN)]
    public async Task ASharedEdgeMergeRefusesRoundnessOutsideTheUnitInterval(double roundness) {
        using PlaneSurface left = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using PlaneSurface right = new(Plane.WorldXY, new Interval(4, 8), new Interval(0, 3));
        using Brep first = left.ToBrep();
        Assert.NotNull(first);
        using Brep second = right.ToBrep();
        Assert.NotNull(second);
        BrepEdge seam0 = Assert.Single(first.Edges, static edge => edge.PointAtStart.X is 4d && edge.PointAtEnd.X is 4d);
        BrepEdge seam1 = Assert.Single(second.Edges, static edge => edge.PointAtStart.X is 4d && edge.PointAtEnd.X is 4d);
        _ = await Expect.FailReasonAsync(new EdgeConnection.Merge { Roundness = roundness }.Run(ModelGrid.Model, (seam0, seam1)), RhinoReason.OutOfRange);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AConnectionRefusesAnInvalidPickOnEitherFace(bool firstInvalid) {
        using PlaneSurface floor = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using PlaneSurface wall = new(new Plane(new Point3d(6, 0, 2), Vector3d.YAxis, Vector3d.ZAxis), new Interval(0, 3), new Interval(0, 3));
        using Brep first = floor.ToBrep();
        Assert.NotNull(first);
        using Brep second = wall.ToBrep();
        Assert.NotNull(second);
        Point3d onFloor = new(4, 1.5d, 0);
        Point3d onWall = new(6, 1.5d, 2);
        EdgeConnection.Connect connect = new() { Picks = Some(firstInvalid ? (Point3d.Unset, onWall) : (onFloor, Point3d.Unset)) };
        _ = await Expect.FailReasonAsync(connect.Run(ModelGrid.Model, (first.Edges[0], second.Edges[0])), RhinoReason.Invalid);
    }
}
