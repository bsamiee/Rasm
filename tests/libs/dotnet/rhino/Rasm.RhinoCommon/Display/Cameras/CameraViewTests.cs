using System.Drawing;
using Rasm.RhinoCommon.Display.Cameras;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display.Cameras;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CameraViewTests {
    private static CameraView Shifted => new(Plane.WorldXY with { Origin = new Point3d(7, -2, 9) }, new Point3d(7, -2, 0),
        new CameraLens.Perspective(double.Atan(0.5)), new FrustumWindow(-1, 3, 0, 2, 2, 50), new Size(400, 200), default);

    [Fact]
    public void TheWiderDiagonalChangesWhenTheOffAxisFieldPassesARightAngle() {
        CameraMeasure.FieldOfView diagonal = new(CameraMeasureAxis.Diagonal);
        CameraView view = Shifted;
        double acute = Vector3d.VectorAngle(new Vector3d(-1, 2, -2), new Vector3d(3, 0, -2));
        Assert.Equal(acute, Assert.Single(diagonal.Of(view).ToSeq()), RhinoMath.SqrtEpsilon);

        Point3d lowerLeft = new(4, -3, 7);
        Point3d upperRight = new(12, 1, 7);
        double wider = Vector3d.VectorAngle(lowerLeft - view.Frame.Origin, upperRight - view.Frame.Origin);
        CameraView framed = new CameraFraming(diagonal, wider).Apply(view).ThrowIfFail();
        Rectangle3d near = framed.SheetAt(view.Window.Near);
        RhinoHost.PointsClose(lowerLeft, near.Corner(0), RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(upperRight, near.Corner(2), RhinoMath.SqrtEpsilon);
        Assert.Equal(wider, Assert.Single(diagonal.Of(framed).ToSeq()), RhinoMath.SqrtEpsilon);
    }

    [Theory]
    [InlineData(CameraMeasureAxis.Horizontal, 5d)]
    [InlineData(CameraMeasureAxis.Vertical, 20d)]
    [InlineData(CameraMeasureAxis.Diagonal, 24d / 5d)]
    public void ARightAngleFieldKeepsTheShiftOfTheLensInTheProjectedNearPlane(CameraMeasureAxis axis, double halfWidthSquared) {
        CameraMeasure.FieldOfView field = new(axis);
        CameraView framed = new CameraFraming(field, double.Pi / 2).Apply(Shifted).ThrowIfFail();
        using ViewportInfo projection = framed.Projection().ThrowIfFail();

        Assert.True(projection.IsPerspectiveProjection);
        double half = double.Sqrt(halfWidthSquared);
        Point3d[] corners = projection.GetNearPlaneCorners();
        Point3d[] expected = [new(8 - half, -1 - half / 2, 7), new(8 + half, -1 - half / 2, 7), new(8 - half, -1 + half / 2, 7), new(8 + half, -1 + half / 2, 7)];
        Assert.Equal(expected.Length, corners.Length);
        Assert.All(corners, (point, index) => RhinoHost.PointsClose(expected[index], point, RhinoMath.SqrtEpsilon));
        Assert.Equal(double.Pi / 2, Assert.Single(field.Of(framed).ToSeq()), RhinoMath.SqrtEpsilon);
    }

    public static TheoryData<CameraLens, Point2d[]> Lenses
        => new() {
            { new CameraLens.Perspective(Math.PI / 4), [new(0d, 0d), new(-10d, -10d), new(-10d, 40d)] },
            { new CameraLens.Parallel(1.5d), [new(0d, -1d), new(0d, 4d), new(-10d, -1d), new(-10d, 4d)] },
        };

    [Theory]
    [MemberData(nameof(Lenses), DisableDiscoveryEnumeration = true)]
    public void OnAPlanACameraCoversAWedgeFromItsEyeOrAStripAsWideAsItsWindow(CameraLens lens, Point2d[] corners) {
        CameraView view = new(new Plane(Point3d.Origin, Vector3d.YAxis, Vector3d.ZAxis), new Point3d(-10d, 0d, 0d), lens,
            new FrustumWindow(-1d, 4d, -2d, 1d, 1d, 50d), new Size(5, 3), default);

        Assert.True(corners.ToFrozenSet().SetEquals(view.Footprint(Plane.WorldXY, new Interval(0d, 10d)).ThrowIfFail()));
    }
}
