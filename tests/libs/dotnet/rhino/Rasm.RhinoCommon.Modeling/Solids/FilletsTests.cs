using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EdgeFilletTests {
    private static Brep Brick(double height) => Assert.IsType<Brep>(new BoundingBox(0, 0, 0, 30, 20, height).ToBrep());

    private static int Upright(Brep brick, double x, double y)
        => Assert.Single(brick.Edges, edge => edge.PointAtStart.X == x && edge.PointAtEnd.X == x && edge.PointAtStart.Y == y && edge.PointAtEnd.Y == y).EdgeIndex;

    // --- [RADII]

    [Fact]
    public async Task ARadiusThatSwellsMidwayIsFollowedBetweenTheEndsOfItsEdge() {
        using Brep post = Brick(100);
        Law swelling = new(static along => 1d + 2d * double.Sin(double.Pi * along));
        using Brep rounded = await RhinoHost.RunAsync(new EdgeFillet().Single(ModelGrid.Model, new EdgeRadii(post, Map((Upright(post, 0, 0), swelling)))));
        Point3d corner = new(0, 0, 50);
        Assert.InRange(rounded.ClosestPoint(corner).DistanceTo(corner), 2.9 * (double.Sqrt(2d) - 1d), 3.1 * (double.Sqrt(2d) - 1d));
    }

    [Fact]
    public async Task ARadiusScaledInTheModelGrowsTowardTheGroundOnEveryEdge() {
        using Brep post = Brick(100);
        EdgeFillet worn = new() { Scale = new ScalarField.Function(static at => 3d - at.Z / 50d, None) };
        using Brep rounded = await RhinoHost.RunAsync(worn.Single(ModelGrid.Model,
            new EdgeRadii(post, Map<int, Law>((Upright(post, 0, 0), 2d), (Upright(post, 30, 20), 2d)))));
        Assert.All(Seq(new Point3d(0, 0, 25), new Point3d(30, 20, 25), new Point3d(0, 0, 75), new Point3d(30, 20, 75)), corner =>
            Assert.Equal(2d * (3d - corner.Z / 50d) * (double.Sqrt(2d) - 1d), rounded.ClosestPoint(corner).DistanceTo(corner), 0.05d));
    }

    // --- [REFUSALS]

    [Fact]
    public async Task EveryBrickComesBackAndAnArrisThatStaysSharpIsNamedByBrickAndEdge() {
        using Brep brick = Brick(4);
        (int worn, int broken, int sharp) = (Upright(brick, 30, 20), Upright(brick, 0, 0), Upright(brick, 30, 0));
        double[] radii = [1d, 2d, 0d];
        using Batch<Shapes<Brep>> bricks = await RhinoHost.RunAsync(new EdgeFillet().AttemptEach(ModelGrid.Model, [
            new EdgeRadii(brick, Map<int, Law>((worn, radii[0]))),
            new EdgeRadii(brick, Map<int, Law>((worn, radii[1]), (broken, 25d), (sharp, 0d))),
            new EdgeRadii(brick, Map<int, Law>((broken, 25d))),
        ]));
        Assert.Equal(radii.Length, bricks.Made.Count);
        Assert.All(bricks.Made, (row, index) => {
            Brep solid = Assert.Single(row.Made.Values);
            Assert.Equal(2400d - (4d - double.Pi) * radii[index] * radii[index], solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
        });
        Assert.Equal(Seq(Seq(1, broken), Seq(2, broken)), bricks.Refused.Map(static row => row.At));
        Finding.Located place = Assert.IsType<Finding.Located>(Assert.Single(Expect.FailedReason(Fin.Fail<Unit>(bricks.Refused[0].Error), RhinoReason.OutOfRange).Findings));
        Assert.Equal(DefectKind.UnroundedEdges, place.Kind);
        RhinoHost.PointsClose(new Point3d(0, 0, 2), Assert.Single(place.At), ModelGrid.Model.Absolute);
    }
}

public sealed class FaceFilletTests {
    [Fact]
    public async Task AChainedRoundFilletRefusesAnOptionItCannotApply() {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        Assert.NotNull(box);
        FilletContact.Faces contact = new((box.Faces[0], Point2d.Origin), (box.Faces[1], Point2d.Origin), 1d);
        await Assert.AllAsync([contact with { AllowExtend = true }, contact with { SecondRadius = Some(2d) }], static async asked => {
            _ = await Expect.FailReasonAsync(new FaceFillet(FilletProfile.Arc) { TangentChain = true }.Run(ModelGrid.Model, asked), RhinoReason.Unsupported);
        });
    }
}
