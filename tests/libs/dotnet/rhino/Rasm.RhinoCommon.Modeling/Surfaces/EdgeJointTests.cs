using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class EdgeJointTests {

    // --- [BLENDING]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ABlendSectionRequiresAFaceChoiceOnEitherSharedEdge(bool firstShared) {
        using Brep solid = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(solid);
        using PlaneSurface surface = new(new Plane(new Point3d(0, 0, 20), Vector3d.ZAxis), new Interval(0, 30), new Interval(0, 20));
        using Brep sheet = surface.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(sheet);
        EdgePick shared = new(solid.Edges[0]);
        EdgePick naked = new(sheet.Edges[0]);
        (EdgePick first, EdgePick second) = firstShared ? (shared, naked) : (naked, shared);
        _ = await Expect.FailReasonAsync(first.Section(first.Edge.Domain.Mid, second, second.Edge.Domain.Mid), RhinoReason.Mismatched);
    }

    [Theory]
    [InlineData(true, true)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(false, false)]
    public async Task ABlendRefusesUnknownContinuityOnEitherEdge(bool sectionOnly, bool firstEdge) {
        using PlaneSurface panel = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep sheet = panel.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(sheet);
        const BlendContinuity Unknown = (BlendContinuity)int.MaxValue;
        EdgePick first = new(sheet.Edges[0]) { Continuity = firstEdge ? Unknown : BlendContinuity.Position };
        EdgePick second = new(sheet.Edges[2]) { Continuity = firstEdge ? BlendContinuity.Position : Unknown };
        Fault<RhinoReason> fault = await (sectionOnly
            ? Expect.FailReasonAsync(first.Section(first.Edge.Domain.Mid, second, second.Edge.Domain.Mid), RhinoReason.Unsupported)
            : Expect.FailReasonAsync(new EdgeJoint.Blend().Run(ModelGrid.Model, (first, second)), RhinoReason.Unsupported));
        Assert.Equal(Unknown, Assert.IsType<BlendContinuity>(fault.Subject));
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(double.NaN)]
    public async Task APlanarBlendRequiresAFiniteNonzeroDirection(double x) {
        using PlaneSurface panel = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep sheet = panel.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(sheet);
        EdgeJoint.Blend blend = new() { PlanarSections = Some(new Vector3d(x, 0d, 0d)) };
        _ = await Expect.FailReasonAsync(blend.Run(ModelGrid.Model, (new EdgePick(sheet.Edges[0]), new EdgePick(sheet.Edges[2]))), RhinoReason.Invalid);
    }

    [Theory]
    [InlineData(true, true)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(false, false)]
    public async Task ABlendRefusesAnIntervalThatExtendsBeyondEitherEdge(bool firstEdge, bool belowStart) {
        using PlaneSurface lower = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using PlaneSurface upper = new(new Plane(new Point3d(0, 0, 5), Vector3d.ZAxis), new Interval(0, 4), new Interval(0, 3));
        using Brep firstFace = lower.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(firstFace);
        using Brep secondFace = upper.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(secondFace);
        EdgePick first = new(firstFace.Edges[0]) { Continuity = BlendContinuity.Position };
        EdgePick second = new(secondFace.Edges[0]) { Continuity = BlendContinuity.Position };
        Interval domain = (firstEdge ? first : second).Edge.Domain;
        Interval outside = belowStart ? new(domain.T0 - domain.Length, domain.Mid) : new(domain.Mid, domain.T1 + domain.Length);
        (EdgePick, EdgePick) selected = firstEdge ? (first with { Domain = Some(outside) }, second) : (first, second with { Domain = Some(outside) });
        _ = await Expect.FailReasonAsync(
            Scopes.Acquired(new EdgeJoint.Blend().Run(ModelGrid.Model, selected)).Map(static _ => unit).Bracket(), RhinoReason.OutOfRange);
    }

    // --- [MATCHING]

    [Theory]
    [InlineData(Continuity.None, Continuity.None)]
    [InlineData(Continuity.C0_locus_continuous, Continuity.C0_continuous)]
    [InlineData(Continuity.C0_continuous, Continuity.C0_locus_continuous)]
    [InlineData(Continuity.Cinfinity_continuous, Continuity.None)]
    [InlineData(Continuity.C0_continuous, Continuity.Cinfinity_continuous)]
    [InlineData(Continuity.Gsmooth_continuous, Continuity.None)]
    [InlineData(Continuity.C0_continuous, Continuity.Gsmooth_continuous)]
    public async Task UnsupportedMatchContinuityIsRefusedAtEitherEnd(Continuity moving, Continuity opposite) {
        using PlaneSurface panel = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep sheet = panel.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(sheet);
        EdgeJoint.Match match = new(moving, opposite);
        _ = await Expect.FailReasonAsync(match.Run(ModelGrid.Model, (new EdgePick(sheet.Edges[0]), new EdgePick(sheet.Edges[2]))), RhinoReason.Unsupported);
    }

    [Theory]
    [InlineData(-double.Epsilon)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task CurvatureRefinementRequiresAFiniteNonnegativeTolerance(double tolerance) {
        using PlaneSurface panel = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep sheet = panel.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(sheet);
        EdgeJoint.Match match = new(Continuity.C0_continuous, Continuity.None) { RefineCurvature = Some(tolerance) };
        _ = await Expect.FailReasonAsync(match.Run(ModelGrid.Model, (new EdgePick(sheet.Edges[0]), new EdgePick(sheet.Edges[2]))), RhinoReason.OutOfRange);
    }

    [Fact]
    public async Task MatchingAnEdgeRefusesAnUnknownIsocurvePreservationMode() {
        using PlaneSurface panel = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using Brep sheet = panel.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(sheet);
        EdgeJoint.Match match = new(Continuity.C0_continuous, Continuity.None) { PreserveIso = (PreserveIsoCurveMethod)int.MaxValue };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(
            match.Run(ModelGrid.Model, (new EdgePick(sheet.Edges[0]), new EdgePick(sheet.Edges[2]))), RhinoReason.Unsupported);
        Assert.Equal(match.PreserveIso, Assert.IsType<PreserveIsoCurveMethod>(fault.Subject));
    }

    // --- [MERGING]

    [Theory]
    [InlineData(-double.Epsilon)]
    [InlineData(1.0000000000000002d)]
    [InlineData(double.NaN)]
    public async Task ASharedEdgeMergeRefusesRoundnessOutsideTheUnitInterval(double roundness) {
        using PlaneSurface left = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using PlaneSurface right = new(Plane.WorldXY, new Interval(4, 8), new Interval(0, 3));
        using Brep first = left.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(first);
        using Brep second = right.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(second);
        BrepEdge seam0 = Assert.Single(first.Edges, static edge => edge.PointAtStart.X is 4d && edge.PointAtEnd.X is 4d);
        BrepEdge seam1 = Assert.Single(second.Edges, static edge => edge.PointAtStart.X is 4d && edge.PointAtEnd.X is 4d);
        _ = await Expect.FailReasonAsync(new EdgeJoint.Merge { Roundness = roundness }.Run(ModelGrid.Model, (new EdgePick(seam0), new EdgePick(seam1))),
            RhinoReason.OutOfRange);
    }

    // --- [CONNECTING]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AConnectionRefusesAnInvalidPickOnEitherFace(bool firstInvalid) {
        using PlaneSurface floor = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        using PlaneSurface wall = new(new Plane(new Point3d(6, 0, 2), Vector3d.YAxis, Vector3d.ZAxis), new Interval(0, 3), new Interval(0, 3));
        using Brep first = floor.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(first);
        using Brep second = wall.ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(second);
        Point3d onFloor = new(4, 1.5d, 0);
        Point3d onWall = new(6, 1.5d, 2);
        EdgeJoint.Connect connect = new() { Picks = Some(firstInvalid ? (Point3d.Unset, onWall) : (onFloor, Point3d.Unset)) };
        _ = await Expect.FailReasonAsync(connect.Run(ModelGrid.Model, (new EdgePick(first.Edges[0]), new EdgePick(second.Edges[0]))), RhinoReason.Invalid);
    }
}
