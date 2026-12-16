using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class FilletsLoftsSweepsShellsTests {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AChainedRoundFilletCannotIgnoreExtensionOrASecondRadius(bool extend) {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 8, 6, 4)).ToBrep();
        BrepFace first = box.Faces[0];
        BrepFace second = box.Faces[1];
        FilletContact.Faces contact = new(
            (first, new Point2d(first.Domain(0).Mid, first.Domain(1).Mid)),
            (second, new Point2d(second.Domain(0).Mid, second.Domain(1).Mid)), 1d) {
            AllowExtend = extend,
            SecondRadius = extend ? None : Some(2d),
        };
        FaceFillet fillet = new(new FilletSection.Rational()) { TangentChain = true };
        _ = await Expect.FailReasonAsync(fillet.Run(ModelGrid.Model, contact), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task AStationOnTheWrongDomainReportsItsProfileBeforeSweepConstruction() {
        using LineCurve path = new(new Line(Point3d.Origin, new Point3d(0, 0, 8)), 10d, 18d);
        using LineCurve upper = new(new Point3d(-3, 0, 6), new Point3d(3, 0, 6));
        using LineCurve lower = new(new Point3d(-2, 0, 2), new Point3d(2, 0, 2));
        Sweep.OnRail sweep = new(new Rail(path)) { Placing = new ProfilePlacing.At([16d, 0.25d]) };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [upper, lower]), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
    }

    [Fact]
    public async Task ASecondProfileCannotBorrowTheFirstProfilesPairOfRailParameters() {
        using LineCurve left = new(Point3d.Origin, new Point3d(0, 0, 8));
        using LineCurve right = new(new Point3d(4, 0, 0), new Point3d(4, 0, 8));
        using LineCurve lower = new(left.PointAtStart, right.PointAtStart);
        using LineCurve upper = new(left.PointAtEnd, right.PointAtEnd);
        Sweep.OnRails sweep = new(left, right) { Placing = new ProfilePlacing.OnBoth([(left.Domain.T0, right.Domain.T0)]) };
        _ = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [lower, upper]), RhinoReason.Mismatched);
    }

    [Fact]
    public async Task ChamferingOneBoxEdgeRemovesATriangularPrism() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep();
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
        using Brep box = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep();
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(new Shell.Hollow([0, box.Faces.Count], 1d).Run(ModelGrid.Model, box), RhinoReason.OutOfRange);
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
        RhinoHost.PointsClose(new Point3d(0, 0, Math.Min(0, distance)), bounds.Min, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(13, 7, Math.Max(0, distance)), bounds.Max, ModelGrid.Model.Absolute);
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

    [Fact]
    public async Task AnObliqueTwoSidedSweepDoublesNormalHeightAndKeepsTheProfileCentered() {
        using PolylineCurve profile = new(new Rectangle3d(Plane.WorldXY, 8, 3).ToPolyline());
        Sweep.Straight sweep = new(new Vector3d(3, 0, 4)) { BothSides = true, Cap = true };
        using Brep prism = await RhinoHost.RunAsync(sweep.Run(ModelGrid.Model, [profile]).Bind(static made => made.Only));
        using VolumeMassProperties mass = VolumeMassProperties.Compute(prism);
        Assert.True(prism.IsSolid);
        Assert.Equal(8d * 3d * 8d, mass.Volume, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(4, 1.5, 0), mass.Centroid, ModelGrid.Model.Absolute);
        Assert.Equal(Point3d.Origin, profile.PointAtStart);
    }

    [Fact]
    public async Task TwoSidedExtrusionCannotSilentlyDiscardATaper() {
        using ArcCurve profile = new(new Circle(3d));
        Sweep.Straight sweep = new(4d * Vector3d.ZAxis) { BothSides = true, Taper = Some<Taper>(new Taper.FromBase(0.1d)) };
        _ = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [profile]), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task AnOutOfDomainStationNamesTheUnsortedProfileThatRequestedIt() {
        using LineCurve rail = new(Point3d.Origin, new Point3d(0, 0, 12)) { Domain = new Interval(2, 8) };
        using ArcCurve section = new(new Circle(3d));
        ProfilePlacing.At placing = new([7d, 1d, 4d]);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(placing.Stations(ModelGrid.Model, new Rail(rail), [section, section, section]), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
    }

    [Fact]
    public async Task AThicknessThatVanishesOnlyAtTheMiddleStationRefusesTheEntirePipe() {
        using LineCurve rail = new(Point3d.Origin, new Point3d(0, 0, 12)) { Domain = new Interval(7, 19) };
        Pipe pipe = new(new Law.Constant(3d)) { Inner = Some<Law>(Law.Even([1d, 3d, 1d]).ThrowIfFail()), Spacing = new Spacing.Count(3) };
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(pipe.Run(ModelGrid.Model, rail), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), failure.Index);
    }

    [Fact]
    public async Task ARuledLoftCannotQuietlyIgnoreAnExtraSection() {
        using LineCurve line = new(Point3d.Origin, new Point3d(2, 0, 0));
        _ = await Expect.FailReasonAsync(new Loft.Ruled().Run(ModelGrid.Model, [line, line, line]), RhinoReason.Mismatched);
    }
}
