using CsCheck;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FilletsLoftsSweepsShellsTests {

    // --- [FILLETS]

    [Fact]
    public async Task ChamferingOneBoxEdgeRemovesATriangularPrism() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep();
        BrepEdge vertical = Assert.Single(box.Edges, static edge => edge.PointAtStart.X is 0d && edge.PointAtEnd.X is 0d && edge.PointAtStart.Y is 0d && edge.PointAtEnd.Y is 0d);
        using Brep chamfer = Assert.Single(await RhinoHost.RunAsync(Fillets.Edges(ModelGrid.Model, box, Map((vertical.EdgeIndex, (Law)new Law.Constant(2d))), new Spacing.Count(2),
            BlendType.Chamfer, RailType.DistanceFromEdge, setbackFillets: false)));
        AssertSolidVolume(chamfer, 6000d - 0.5 * 2 * 2 * 10);
        Assert.Equal(6000d, box.GetVolume(), box.GetArea() * ModelGrid.Model.Absolute);
        Assert.False(chamfer.IsPointInside(new Point3d(0.7, 0.9, 5), ModelGrid.Model.Absolute, strictlyIn: true));
        Assert.True(chamfer.IsPointInside(new Point3d(1.3, 1.1, 5), ModelGrid.Model.Absolute, strictlyIn: true));
        Assert.True(chamfer.IsPointInside(new Point3d(29, 19, 5), ModelGrid.Model.Absolute, strictlyIn: true));
    }

    // --- [LOFTS]

    [Fact]
    public Task StraightLoftBetweenParallelSectionsHasTheAreaOfTheirRuledRectangle()
        => ModelGrid.Size.Select(ModelGrid.Size).SampleAsync(static async (width, height) => {
            using LineCurve first = new(new Point3d(0, 0, 3), new Point3d(width, 0, 3));
            using LineCurve second = new(new Point3d(0, height, 3), new Point3d(width, height, 3));
            using Brep loft = Assert.Single(await RhinoHost.RunAsync(new Loft([first, second]) { Type = LoftType.Straight }.ToBreps(ModelGrid.Model)));
            Assert.True(loft.IsValidWithLog(out string log), log);
            Assert.False(loft.IsSolid);
            Assert.Equal(width * height, loft.GetArea(), 2d * (width + height) * ModelGrid.Model.Absolute);
            BoundingBox bounds = loft.GetBoundingBox(accurate: true);
            Assert.InRange(bounds.Min.DistanceTo(new Point3d(0, 0, 3)) + bounds.Max.DistanceTo(new Point3d(width, height, 3)), 0d, ModelGrid.Model.Absolute);
        });

    // --- [SWEEPS]

    [Theory]
    [InlineData(0d, 0d)]
    [InlineData(1.5, 1.5)]
    [InlineData(1.5, 2.5)]
    public async Task FlatCappedStraightPipeHasTheAnalyticVolumeOfACylinderOrAnnulus(double innerStart, double innerEnd) {
        const double Length = 27d;
        const double Radius = 4d;
        using LineCurve rail = new(Point3d.Origin, new Point3d(0, 0, Length)) { Domain = new Interval(0d, 1d) };
        Pipe pipe = new(rail, new Law.Constant(Radius), new Spacing.Count(2)) {
            Inner = innerStart is 0d ? None : Some<Law>(new Law.Linear(innerStart, innerEnd)),
            Cap = PipeCapMode.Flat,
        };
        using Brep result = Assert.Single(await RhinoHost.RunAsync(pipe.ToBreps(ModelGrid.Model)));
        AssertSolidVolume(result, Math.PI * Length * (Radius * Radius - (innerStart * innerStart + innerStart * innerEnd + innerEnd * innerEnd) / 3d));
        BoundingBox bounds = result.GetBoundingBox(accurate: true);
        Assert.InRange(bounds.Min.DistanceTo(new Point3d(-Radius, -Radius, 0)) + bounds.Max.DistanceTo(new Point3d(Radius, Radius, Length)), 0d, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task TaperedPipeUsesNormalizedParametersEvenOnAReparameterizedRail() {
        const double Length = 27d;
        using LineCurve rail = new(Point3d.Origin, new Point3d(0, 0, Length)) { Domain = new Interval(3d, 14d) };
        Pipe pipe = new(rail, new Law.Linear(2d, 4d), new Spacing.Count(2)) { Cap = PipeCapMode.Flat };
        using Brep result = Assert.Single(await RhinoHost.RunAsync(pipe.ToBreps(ModelGrid.Model)));
        AssertSolidVolume(result, Math.PI * Length * ((4d + 8d + 16d) / 3d));
        Assert.False(result.IsPointInside(new Point3d(3, 0, 1), ModelGrid.Model.Absolute, strictlyIn: true));
        Assert.True(result.IsPointInside(new Point3d(3, 0, 26), ModelGrid.Model.Absolute, strictlyIn: true));
    }

    // --- [SHELLS]

    [Fact]
    public async Task InvalidRemovedFaceIndexFailsBeforeShellConstruction() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep();
        Fault<RhinoReason> failure = (await RhinoHost.RunSafeAsync(Shells.Shell(ModelGrid.Model, box, [0, box.Faces.Count], 1d))).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.OutOfRange, failure.Reason);
        Assert.Equal(Some(1), failure.Index);
    }

    [Theory]
    [InlineData(2d)]
    [InlineData(-2d)]
    public async Task SignedSolidOffsetOfAPlaneEnclosesTheSlabBetweenTheTwoPlanes(double distance) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 13), new Interval(0, 7));
        using Brep plane = surface.ToBrep();
        OffsetResult offset = await RhinoHost.RunAsync(Shells.Offset(ModelGrid.Model, plane, distance, solid: true, extend: true, shrink: false));
        using Brep slab = Assert.Single(offset.Offsets);
        offset.Blends.Iter(static blend => blend.Dispose());
        offset.Walls.Iter(static wall => wall.Dispose());
        AssertSolidVolume(slab, 13d * 7d * Math.Abs(distance));
        BoundingBox bounds = slab.GetBoundingBox(accurate: true);
        Assert.InRange(bounds.Min.DistanceTo(new Point3d(0, 0, Math.Min(0, distance))) + bounds.Max.DistanceTo(new Point3d(13, 7, Math.Max(0, distance))), 0d, ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task BlendRequiresAnExplicitSideForAnEdgeSharedByTwoFaces(bool firstAmbiguous) {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep();
        using PlaneSurface surface = new(new Plane(new Point3d(0, 0, 20), Vector3d.ZAxis), new Interval(0, 30), new Interval(0, 20));
        using Brep plane = surface.ToBrep();
        BlendEdge ambiguous = new(box.Edges[0], BlendContinuity.Position);
        BlendEdge unambiguous = new(plane.Edges[0], BlendContinuity.Position);
        BlendEdge first = firstAmbiguous ? ambiguous : unambiguous;
        BlendEdge second = firstAmbiguous ? unambiguous : ambiguous;
        Fault<RhinoReason> failure = (await RhinoHost.RunSafeAsync(Shells.BlendShape(first, first.Edge.Domain.Mid, second, second.Edge.Domain.Mid))).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Mismatched, failure.Reason);
    }

    [Fact]
    public async Task ExplicitSharedEdgeSideAllowsABlendBetweenTheRequestedInteriorParameters() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep();
        using PlaneSurface surface = new(new Plane(new Point3d(0, 0, 20), Vector3d.ZAxis), new Interval(0, 30), new Interval(0, 20));
        using Brep plane = surface.ToBrep();
        BrepEdge shared = box.Edges[0];
        BlendEdge first = new(shared, BlendContinuity.Position) { Face = Some(box.Faces[shared.AdjacentFaces()[0]]) };
        BlendEdge second = new(plane.Edges[0], BlendContinuity.Position);
        double t0 = first.Edge.Domain.ParameterAt(0.25);
        double t1 = second.Edge.Domain.ParameterAt(0.75);
        using Curve blend = await RhinoHost.RunAsync(Shells.BlendShape(first, t0, second, t1));
        Assert.True(blend.IsValidWithLog(out string log), log);
        Assert.InRange(blend.PointAtStart.DistanceTo(first.Edge.PointAt(t0)) + blend.PointAtEnd.DistanceTo(second.Edge.PointAt(t1)), 0d, ModelGrid.Model.Absolute);
    }

    // --- [ORACLES]

    private static void AssertSolidVolume(Brep brep, double expected) {
        Assert.True(brep.IsValidTopology(out string topology), topology);
        Assert.True(brep.IsValidGeometry(out string geometry), geometry);
        Assert.True(brep.IsSolid);
        Assert.Equal(expected, brep.GetVolume(), brep.GetArea() * ModelGrid.Model.Absolute);
    }
}
