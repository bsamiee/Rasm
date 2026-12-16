using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class FilletsLoftsSweepsShellsTests {
    [Fact]
    public async Task ChamferingOneBoxEdgeRemovesATriangularPrism() {
        using Brep? solid = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep();
        Brep box = Assert.IsType<Brep>(solid);
        BrepEdge vertical = Assert.Single(box.Edges, static edge => edge.PointAtStart.X is 0d && edge.PointAtEnd.X is 0d && edge.PointAtStart.Y is 0d && edge.PointAtEnd.Y is 0d);
        EdgeFillet fillet = new(Map<int, Law>((vertical.EdgeIndex, new Law.Constant(2d)))) { Blend = BlendType.Chamfer, Rail = RailType.DistanceFromEdge };
        using Brep chamfer = await RhinoHost.RunAsync(fillet.Run(ModelGrid.Model, box).Bind(static made => made.Only));
        Assert.True(chamfer.IsSolid);
        Assert.Equal(6000d - 0.5 * 2 * 2 * 10, chamfer.GetVolume(), chamfer.GetArea() * ModelGrid.Model.Absolute);
        Assert.Equal(6000d, box.GetVolume(), box.GetArea() * ModelGrid.Model.Absolute);
        Assert.False(chamfer.IsPointInside(new Point3d(0.7, 0.9, 5), ModelGrid.Model.Absolute, strictlyIn: true));
        Assert.True(chamfer.IsPointInside(new Point3d(1.3, 1.1, 5), ModelGrid.Model.Absolute, strictlyIn: true));
        Assert.True(chamfer.IsPointInside(new Point3d(29, 19, 5), ModelGrid.Model.Absolute, strictlyIn: true));
    }

    [Fact]
    public async Task InvalidRemovedFaceIndexFailsBeforeShellConstruction() {
        using Brep? solid = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep();
        Brep box = Assert.IsType<Brep>(solid);
        Fault<RhinoReason> failure =
            (await RhinoHost.RunSafeAsync(new Shell.Hollow([0, box.Faces.Count], 1d).Run(ModelGrid.Model, box))).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.OutOfRange, failure.Reason);
        Assert.Equal(Some(1), failure.Index);
    }

    [Theory]
    [InlineData(2d)]
    [InlineData(-2d)]
    public async Task SignedSolidOffsetOfAPlaneEnclosesTheSlabBetweenTheTwoPlanes(double distance) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 13), new Interval(0, 7));
        using Brep? sheet = surface.ToBrep();
        using ShellShapes offset = await RhinoHost.RunAsync(new Shell.Offset(distance) { Solid = true }.Run(ModelGrid.Model, Assert.IsType<Brep>(sheet)));
        Brep slab = Assert.Single(offset.Values);
        Assert.True(slab.IsSolid);
        Assert.Equal(13d * 7d * Math.Abs(distance), slab.GetVolume(), slab.GetArea() * ModelGrid.Model.Absolute);
        BoundingBox bounds = slab.GetBoundingBox(accurate: true);
        Assert.InRange(
            bounds.Min.DistanceTo(new Point3d(0, 0, Math.Min(0, distance))) + bounds.Max.DistanceTo(new Point3d(13, 7, Math.Max(0, distance))), 0d, ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task BlendRequiresAnExplicitSideForAnEdgeSharedByTwoFaces(bool firstAmbiguous) {
        using Brep? solid = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep();
        using PlaneSurface surface = new(new Plane(new Point3d(0, 0, 20), Vector3d.ZAxis), new Interval(0, 30), new Interval(0, 20));
        using Brep? sheet = surface.ToBrep();
        EdgePick ambiguous = new(Assert.IsType<Brep>(solid).Edges[0]) { Continuity = BlendContinuity.Position };
        EdgePick unambiguous = new(Assert.IsType<Brep>(sheet).Edges[0]) { Continuity = BlendContinuity.Position };
        EdgePick first = firstAmbiguous ? ambiguous : unambiguous;
        EdgePick second = firstAmbiguous ? unambiguous : ambiguous;
        Fault<RhinoReason> failure =
            (await RhinoHost.RunSafeAsync(first.Section(first.Edge.Domain.Mid, second, second.Edge.Domain.Mid))).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Mismatched, failure.Reason);
    }

    [Fact]
    public Task ASlopingStraightLoftHasTheAreaOfItsTrapezoid()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (bottom, top, rise, run) => {
            using LineCurve first = new(Point3d.Origin, new Point3d(bottom, 0, 0));
            using LineCurve second = new(new Point3d(0, run, rise), new Point3d(top, run, rise));
            using Brep loft = await RhinoHost.RunAsync(new Loft.Sections { Type = LoftType.Straight }
                .Run(ModelGrid.Model, [first, second]).Bind(static made => made.Only));
            double slant = double.Hypot(run, rise);
            double perimeter = bottom + top + slant + double.Hypot(slant, top - bottom);
            Assert.Equal((bottom + top) * slant / 2d, loft.GetArea(), perimeter * ModelGrid.Model.Absolute);
        }, iter: 20);

    [Fact]
    public Task AFlatCappedTaperedPipeEnclosesTheOuterFrustumMinusItsBoreOnAnyRailDomain()
        => Gen.Int[15, 45].Select(Gen.Int[3, 6], Gen.Int[7, 10], Gen.Bool, Gen.Int[-20, 20]).SampleAsync(
            static async (length, start, end, hollow, origin) => {
                using LineCurve rail = new(Point3d.Origin, new Point3d(0, 0, length)) { Domain = new Interval(origin, origin + 9) };
                Pipe pipe = new(new Law.Linear(start, end)) {
                    Inner = hollow ? Some<Law>(new Law.Linear(1d, 2d)) : None,
                    Cap = PipeCapMode.Flat,
                };
                using Brep result = await RhinoHost.RunAsync(pipe.Run(ModelGrid.Model, rail).Bind(static made => made.Only));
                double volume = double.Pi * length / 3d * (start * start + start * end + end * end - (hollow ? 7d : 0d));
                Assert.True(result.IsSolid);
                Assert.Equal(volume, result.GetVolume(), result.GetArea() * ModelGrid.Model.Absolute);
                double middle = (start + end) / 2d;
                Assert.False(result.IsPointInside(new Point3d(middle, 0, 1), ModelGrid.Model.Absolute, strictlyIn: true));
                Assert.True(result.IsPointInside(new Point3d(middle, 0, length - 1), ModelGrid.Model.Absolute, strictlyIn: true));
            }, iter: 20);
}
