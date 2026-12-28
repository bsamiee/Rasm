using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EdgeFilletTests {

    // --- [FIXTURES]

    private static Brep Brick(double length, double width, double height) => Assert.IsType<Brep>(new BoundingBox(0, 0, 0, length, width, height).ToBrep());

    private static int Upright(Brep brick, double x, double y)
        => Assert.Single(brick.Edges, edge => edge.PointAtStart.X == x && edge.PointAtEnd.X == x && edge.PointAtStart.Y == y && edge.PointAtEnd.Y == y).EdgeIndex;

    private static double Removed(double radius, double length) => (1d - double.Pi / 4d) * radius * radius * length;

    // --- [SECTIONS]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AnEdgeFilletRefusesUnknownBlendOrRailModes(bool invalidBlend) {
        using Brep box = Brick(8, 6, 4);
        EdgeFillet fillet = new() {
            Blend = invalidBlend ? (BlendType)int.MaxValue : BlendType.Fillet,
            Rail = invalidBlend ? RailType.RollingBall : (RailType)int.MaxValue,
        };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(
            fillet.Run(ModelGrid.Model, new EdgeRadii(box, Map<int, Law>((0, 1d)))), RhinoReason.Unsupported);
        Assert.Equal(invalidBlend ? fillet.Blend : fillet.Rail, fault.Subject);
    }

    [Fact]
    public Task ChamferingOneBoxEdgeRemovesATriangularPrism()
        => Gen.Int[10, 20].Select(Gen.Int[2, 4]).SampleAsync(static async (height, setback) => {
            using Brep box = Brick(30, 20, height);
            EdgeFillet chamfer = new() { Blend = BlendType.Chamfer, Rail = RailType.DistanceFromEdge };
            using Brep cut = await RhinoHost.RunAsync(chamfer.Single(ModelGrid.Model, new EdgeRadii(box, Map<int, Law>((Upright(box, 0, 0), setback)))));
            double volume = 30d * 20d * height;
            double cutArea = setback * (double.Sqrt(2d) * height + setback);
            Assert.True(cut.IsSolid);
            Assert.Equal(volume - 0.5d * setback * setback * height, cut.GetVolume(), cutArea * ModelGrid.Model.Absolute);
            Assert.Equal(volume, box.GetVolume(), box.GetArea() * ModelGrid.Model.Absolute);
        }, iter: 12);

    // --- [RADII]

    [Fact]
    public async Task ARadiusThatSwellsMidwayIsFollowedBetweenTheEndsOfItsEdge() {
        using Brep box = Brick(30, 20, 100);
        Law swelling = new(static along => 1d + 2d * double.Sin(double.Pi * along));
        using Brep rounded = await RhinoHost.RunAsync(new EdgeFillet().Single(ModelGrid.Model, new EdgeRadii(box, Map((Upright(box, 0, 0), swelling)))));
        Point3d corner = new(0, 0, 50);
        Assert.InRange(rounded.ClosestPoint(corner).DistanceTo(corner), 2.9 * (double.Sqrt(2d) - 1d), 3.1 * (double.Sqrt(2d) - 1d));
    }

    [Fact]
    public async Task ARadiusScaledInTheModelGrowsTowardTheGroundOnEveryEdge() {
        using Brep box = Brick(30, 20, 100);
        EdgeFillet worn = new() { Scale = new ScalarField.Function(static at => 3d - at.Z / 50d, None) };
        using Brep rounded = await RhinoHost.RunAsync(worn.Single(ModelGrid.Model,
            new EdgeRadii(box, Map<int, Law>((Upright(box, 0, 0), 2d), (Upright(box, 30, 20), 2d)))));
        Assert.All(Seq(new Point3d(0, 0, 25), new Point3d(30, 20, 25), new Point3d(0, 0, 75), new Point3d(30, 20, 75)), corner =>
            Assert.Equal(2d * (3d - corner.Z / 50d) * (double.Sqrt(2d) - 1d), rounded.ClosestPoint(corner).DistanceTo(corner), 0.05d));
    }

    [Fact]
    public async Task AnEdgeWithNoRadiusStaysSharp() {
        using Brep box = Brick(30, 20, 10);
        using Shapes<Brep> kept = await RhinoHost.RunAsync(new EdgeFillet().Run(ModelGrid.Model, new EdgeRadii(box, Map<int, Law>((0, 0d)))));
        Brep sharp = Assert.Single(kept.Values);
        Assert.NotSame(box, sharp);
        Assert.Equal(6000d, sharp.GetVolume(), sharp.GetArea() * ModelGrid.Model.Absolute);
    }

    // --- [REFUSALS]

    [Fact]
    public async Task AnEdgeShorterThanItsRadiusIsRefusedInPlaceWhileTheOtherIsRounded() {
        using Brep box = Brick(30, 20, 4);
        (int worn, int broken) = (Upright(box, 30, 20), Upright(box, 0, 0));
        using Shapes<Brep> rounded = await RhinoHost.RunAsync(new EdgeFillet().Attempt(ModelGrid.Model,
            new EdgeRadii(box, Map<int, Law>((worn, 2d), (broken, 25d)))));
        Brep solid = Assert.Single(rounded.Values);
        Assert.Equal(2400d - Removed(2d, 4d), solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
        (Seq<int> at, Error error) = Assert.Single(rounded.Refused);
        Assert.Equal(Seq(broken), at);
        Finding.Located place = Assert.IsType<Finding.Located>(Assert.Single(Expect.FailedReason(Fin.Fail<Unit>(error), RhinoReason.OutOfRange).Findings));
        Assert.Equal(DefectKind.UnroundedEdges, place.Kind);
        RhinoHost.PointsClose(new Point3d(0, 0, 2), Assert.Single(place.At), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task EveryBrickComesBackAndAnArrisThatStaysSharpIsNamedByBrickAndEdge() {
        using Brep box = Brick(30, 20, 4);
        int edge = Upright(box, 0, 0);
        using Batch<Shapes<Brep>> bricks = await RhinoHost.RunAsync(new EdgeFillet().AttemptEach(ModelGrid.Model,
            Seq(1d, 25d, 3d).Map(radius => new EdgeRadii(box, Map<int, Law>((edge, radius))))));
        Assert.Equal(Seq(1, edge), Assert.Single(bricks.Refused).At);
        Assert.All(bricks.Made.Zip(Seq(1d, 0d, 3d)), static row => {
            Brep solid = Assert.Single(row.First.Made.Values);
            Assert.Equal(2400d - Removed(row.Second, 4d), solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
        });
    }
}

public sealed class FaceFilletTests {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AChainedRoundFilletRefusesAnOptionItCannotApply(bool extend) {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        Assert.NotNull(box);
        BrepFace first = box.Faces[0];
        BrepFace second = box.Faces[1];
        FilletContact.Faces contact = new(
            (first, new Point2d(first.Domain(0).Mid, first.Domain(1).Mid)),
            (second, new Point2d(second.Domain(0).Mid, second.Domain(1).Mid)), 1d) {
            AllowExtend = extend,
            SecondRadius = extend ? None : Some(2d),
        };
        FaceFillet fillet = new(FilletProfile.Arc) { TangentChain = true };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(fillet.Run(ModelGrid.Model, contact), RhinoReason.Unsupported);
        Assert.Equal((contact, fillet.Section), Assert.IsType<(FilletContact.Faces, FilletSection)>(fault.Subject));
    }
}
