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
    public Task ReversingTheExtradosStillPairsRadialJointsAndDistributesTheWeightOfTheHalfAnnulus()
        => Gen.Int[3, 8].SampleAsync(static async blocks => {
            Plane frame = Wall;
            using ArcCurve inner = new(new Arc(frame, 3d, double.Pi));
            using ArcCurve outer = new(new Arc(frame, 5d, double.Pi));
            Assert.True(outer.Reverse());

            ThrustSection section = await RhinoHost.RunAsync(new ThrustSubject.Ring(inner, outer, blocks) { Density = 2d }.Run(ModelGrid.Model));

            Assert.Equal(blocks + 1, section.Ring.Joints.Count);
            Assert.All(section.Ring.Joints, (joint, index) => {
                (double sin, double cos) = double.SinCos(index * double.Pi / blocks);
                RhinoHost.PointsClose(frame.PointAt(3d * cos, 3d * sin), section.PointAt(joint.Intrados), ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(frame.PointAt(5d * cos, 5d * sin), section.PointAt(joint.Extrados), ModelGrid.Model.Absolute);
            });
            Assert.All(section.Ring.Blocks, loads => Assert.InRange(
                (section.VectorAt(Assert.Single(loads).Force) + 16d * double.Pi / blocks * Vector3d.ZAxis).Length, 0d, ModelGrid.Model.Absolute));
        }, iter: 12);

    [Fact]
    public Task EachJointRunsAlongTheIntradosNormalToAnEccentricExtrados()
        => Gen.Int[3, 8].SampleAsync(static async blocks => {
            const double Centre = 11d / 12d;
            const double Radius = 61d / 12d;
            Plane frame = Wall;
            using ArcCurve inner = new(new Arc(frame, 3d, double.Pi));
            using ArcCurve outer = new(new Arc(frame.PointAt(5d, 0d), frame.PointAt(0d, 6d), frame.PointAt(-5d, 0d)));

            ThrustSection section = await RhinoHost.RunAsync(new ThrustSubject.Ring(inner, outer, blocks) { Density = 1d }.Run(ModelGrid.Model));

            Assert.Equal(blocks + 1, section.Ring.Joints.Count);
            Assert.All(section.Ring.Joints, (joint, index) => {
                (double sin, double cos) = double.SinCos(index * double.Pi / blocks);
                double reach = Centre * sin + double.Sqrt(Radius * Radius - Centre * Centre * cos * cos);
                RhinoHost.PointsClose(frame.PointAt(3d * cos, 3d * sin), section.PointAt(joint.Intrados), ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(frame.PointAt(reach * cos, reach * sin), section.PointAt(joint.Extrados), ModelGrid.Model.Absolute);
            });
        }, iter: 12);

    [Theory]
    [InlineData(true, true)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    public async Task AClosedRailHasNoSpringingAndIsRefused(bool closedInside, bool closedOutside) {
        using ArcCurve inner = closedInside ? new(new Circle(Wall, 3d)) : new(new Arc(Wall, 3d, double.Pi));
        using ArcCurve outer = closedOutside ? new(new Circle(Wall, 5d)) : new(new Arc(Wall, 5d, double.Pi));
        ThrustSubject.Ring ring = new(inner, outer, 6) { Density = 1d };
        Assert.Equal(nameof(Curve.IsClosed), (await Expect.FailReasonAsync(ring.Run(ModelGrid.Model), RhinoReason.Mismatched)).Subject);
    }

    // --- [SPRINGING]

    [Fact]
    public async Task AJointShorterThanModelToleranceCannotSetTheSpringingDirection() {
        using Brep lower = Assert.IsType<Brep>(new BoundingBox(-8, -2, 0, 0, 2, 4).ToBrep());
        using Brep upper = Assert.IsType<Brep>(new BoundingBox(-0.75 * ModelGrid.Model.Absolute, -2, 4, 7, 2, 9).ToBrep());
        ThrustSubject.Solids blocks = new([lower, upper]) { Density = 1d };
        Assert.Equal(Some(0), (await Expect.FailReasonAsync(blocks.Run(ModelGrid.Model), RhinoReason.Missing)).Index);
    }

    [Fact]
    public async Task AShortParallelEdgeCannotDisplaceTheLongSpringingFace() {
        double shortEdge = ModelGrid.Model.Absolute * 0.75;
        using Brep lower = Assert.IsType<Brep>(Brep.CreateFromBox([
            new Point3d(-1, -2, 0), new Point3d(-1 + shortEdge, -2, 0), new Point3d(-1 + shortEdge, 2, 0), new Point3d(-1, 2, 0),
            new Point3d(-6, -2, 4), new Point3d(6, -2, 4), new Point3d(6, 2, 4), new Point3d(-6, 2, 4),
        ]));
        using Brep upper = Assert.IsType<Brep>(new BoundingBox(-1, -2, 4, 7, 2, 9).ToBrep());

        ThrustSection section = await RhinoHost.RunAsync(new ThrustSubject.Solids([lower, upper]) { Density = 1d }.Run(ModelGrid.Model));

        Point3d[] springing = [section.PointAt(section.Ring.Joints[0].Intrados), section.PointAt(section.Ring.Joints[0].Extrados)];
        Assert.Collection(springing.OrderBy(static point => point.Z),
            bottom => RhinoHost.PointsClose(new Point3d(-1 + shortEdge, 0, 0), bottom, ModelGrid.Model.Absolute),
            static top => RhinoHost.PointsClose(new Point3d(6, 0, 4), top, ModelGrid.Model.Absolute));
    }
}
