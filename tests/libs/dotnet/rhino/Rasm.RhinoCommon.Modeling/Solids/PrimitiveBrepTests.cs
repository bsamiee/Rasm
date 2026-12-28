using CsCheck;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrimitiveBrepTests {
    [Fact]
    public Task ACylinderClosesAroundASeamAtTheAngleAsked()
        => ModelGrid.Frame.Select(ModelGrid.Size, ModelGrid.Fraction).SampleAsync(static async (frame, radius, share) => {
            double seam = share * double.Tau;
            Revolution cylinder = new(new Cylinder(new Circle(frame, radius)) { Height1 = 2d, Height2 = 9d }) { Angles = new(seam, seam + double.Tau) };
            using Brep solid = await RhinoHost.RunAsync(new PrimitiveBrep().Run(ModelGrid.Model, cylinder));
            Assert.True(solid.IsSolid);
            Assert.Equal(BrepSolidOrientation.Outward, solid.SolidOrientation);
            BrepEdge wall = Assert.Single(solid.Edges, static edge => !edge.IsClosed);
            RhinoHost.PointsClose(
                frame.PointAt(radius * double.Cos(seam), radius * double.Sin(seam), 5.5d), wall.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);
        }, iter: 16);

    [Fact]
    public async Task ATubeSeamTurnedHalfwayStandsInsideTheRing() {
        using Brep ring = await RhinoHost.RunAsync(new PrimitiveBrep().Run(
            ModelGrid.Model, new Revolution(new Torus(Plane.WorldXY, 9d, 2d)) { ProfileAngles = new Interval(double.Pi, 3d * double.Pi) }));
        Assert.True(ring.IsSolid);
        Assert.Contains(ring.Edges, static edge => double.Abs(edge.GetLength() - 7d * double.Tau) <= ModelGrid.Model.Absolute);
        Assert.DoesNotContain(ring.Edges, static edge => double.Abs(edge.GetLength() - 11d * double.Tau) <= ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ABaseballSeamTurnsWithThePlaneOfItsSphere() {
        Plane tilted = new(new Point3d(4d, -3d, 7d), new Vector3d(1d, 2d, 2d));
        PrimitiveBrep operation = new() { SphereSeams = SphereSeams.Baseball };
        using Brep level = await RhinoHost.RunAsync(operation.Run(ModelGrid.Model, new Sphere(Plane.WorldXY, 5d)));
        using Brep turned = await RhinoHost.RunAsync(operation.Run(ModelGrid.Model, new Sphere(tilted, 5d)));
        Assert.True(turned.IsSolid);
        Transform placed = Transform.PlaneToPlane(Plane.WorldXY, tilted);
        Assert.All(level.Vertices, vertex => Assert.Contains(turned.Vertices, other =>
            other.Location.DistanceTo(placed * vertex.Location) <= 0.01d));
    }
}
