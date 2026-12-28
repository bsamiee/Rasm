using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EdgeFilletTests {
    private static Brep Brick(double length, double width, double height) => Assert.IsType<Brep>(new BoundingBox(0, 0, 0, length, width, height).ToBrep());

    private static int Upright(Brep brick, double x, double y)
        => Assert.Single(brick.Edges, edge => edge.PointAtStart.X == x && edge.PointAtEnd.X == x && edge.PointAtStart.Y == y && edge.PointAtEnd.Y == y).EdgeIndex;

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

    [Fact]
    public async Task ARadiusThatSwellsMidwayIsFollowedBetweenTheEndsOfItsEdge() {
        using Brep box = Brick(30, 20, 100);
        Law swelling = new(static along => 1d + 2d * double.Sin(double.Pi * along));
        using Brep rounded = await RhinoHost.RunAsync(new EdgeFillet().Single(ModelGrid.Model, new EdgeRadii(box, Map((Upright(box, 0, 0), swelling)))));
        Point3d corner = new(0, 0, 50);
        Assert.InRange(rounded.ClosestPoint(corner).DistanceTo(corner), 2.9 * (double.Sqrt(2d) - 1d), 3.1 * (double.Sqrt(2d) - 1d));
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
