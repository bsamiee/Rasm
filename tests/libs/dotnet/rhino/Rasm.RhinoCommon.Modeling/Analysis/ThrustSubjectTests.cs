using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ThrustSubjectTests {
    private static Plane Wall => new(new Point3d(11, -2, 5), new Vector3d(3, 4, 0), Vector3d.ZAxis);

    // --- [RINGS]

    [Fact]
    public Task JointsRunNormalToTheIntradosAndPartTheWeightOfTheRingWhicheverWayItsExtradosIsDrawn()
        => Gen.Int[3, 8].Select(Gen.Bool).SampleAsync(static async (blocks, reversed) => {
            const double Centre = 11d / 12d;
            const double Radius = 61d / 12d;
            Plane frame = Wall;
            using ArcCurve inner = new(new Arc(frame, 3d, double.Pi));
            using ArcCurve outer = new(new Arc(frame.PointAt(reversed ? -5d : 5d, 0d), frame.PointAt(0d, 6d), frame.PointAt(reversed ? 5d : -5d, 0d)));

            ThrustSection section = await RhinoHost.RunAsync(new ThrustSubject.Ring(inner, outer, blocks) { Density = 2d }.Run(ModelGrid.Model));

            Assert.Equal(blocks + 1, section.Ring.Joints.Count);
            Assert.All(section.Ring.Joints, (joint, index) => {
                (double sin, double cos) = double.SinCos(index * double.Pi / blocks);
                double reach = Centre * sin + double.Sqrt(Radius * Radius - Centre * Centre * cos * cos);
                RhinoHost.PointsClose(frame.PointAt(3d * cos, 3d * sin), section.PointAt(joint.Intrados), ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(frame.PointAt(reach * cos, reach * sin), section.PointAt(joint.Extrados), ModelGrid.Model.Absolute);
            });
            double area = Radius * Radius * (double.Pi / 2d + double.Asin(Centre / Radius)) + 5d * Centre - 4.5d * double.Pi;
            Vector3d weight = section.Ring.Blocks.Fold(Vector3d.Zero, (sum, loads) => sum + section.VectorAt(Assert.Single(loads).Force));
            Assert.InRange((weight + 2d * area * Vector3d.ZAxis).Length, 0d, 2d * blocks * ModelGrid.Model.Absolute);
        }, iter: 12);

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AClosedRailHasNoSpringingAndIsRefused(bool intrados) {
        using ArcCurve open = new(new Arc(Wall, intrados ? 5d : 3d, double.Pi));
        using ArcCurve closed = new(new Circle(Wall, intrados ? 3d : 5d));
        ThrustSubject.Ring ring = new(intrados ? closed : open, intrados ? open : closed, 6) { Density = 1d };
        Assert.Equal(nameof(Curve.IsClosed), (await Expect.FailReasonAsync(ring.Run(ModelGrid.Model), RhinoReason.Mismatched)).Subject);
    }

    // --- [SPRINGING]

    [Fact]
    public async Task AJointShorterThanModelToleranceCannotSetTheSpringingDirection() {
        using Brep lower = new BoundingBox(-8, -2, 0, 0, 2, 4).ToBrep();
        using Brep upper = new BoundingBox(-0.75 * ModelGrid.Model.Absolute, -2, 4, 7, 2, 9).ToBrep();
        ThrustSubject.Solids blocks = new([lower, upper]) { Density = 1d };
        Assert.Equal(Some(0), (await Expect.FailReasonAsync(blocks.Run(ModelGrid.Model), RhinoReason.Missing)).Index);
    }

    [Fact]
    public async Task AShortParallelEdgeCannotDisplaceTheLongSpringingFace() {
        double shortEdge = ModelGrid.Model.Absolute * 0.75;
        using Brep lower = Brep.CreateFromBox([
            new Point3d(-1, -2, 0), new Point3d(-1 + shortEdge, -2, 0), new Point3d(-1 + shortEdge, 2, 0), new Point3d(-1, 2, 0),
            new Point3d(-6, -2, 4), new Point3d(6, -2, 4), new Point3d(6, 2, 4), new Point3d(-6, 2, 4),
        ]);
        using Brep upper = new BoundingBox(-1, -2, 4, 7, 2, 9).ToBrep();

        ThrustSection section = await RhinoHost.RunAsync(new ThrustSubject.Solids([lower, upper]) { Density = 1d }.Run(ModelGrid.Model));

        Point3d[] springing = [section.PointAt(section.Ring.Joints[0].Intrados), section.PointAt(section.Ring.Joints[0].Extrados)];
        Assert.Collection(springing.OrderBy(static point => point.Z),
            bottom => RhinoHost.PointsClose(new Point3d(-1 + shortEdge, 0, 0), bottom, ModelGrid.Model.Absolute),
            static top => RhinoHost.PointsClose(new Point3d(6, 0, 4), top, ModelGrid.Model.Absolute));
    }
}
