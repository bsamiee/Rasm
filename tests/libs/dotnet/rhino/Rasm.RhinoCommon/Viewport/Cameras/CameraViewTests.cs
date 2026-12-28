using System.Drawing;
using Rasm.RhinoCommon.Viewport.Cameras;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Viewport.Cameras;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CameraViewTests {
    public static TheoryData<CameraLens, Point2d[]> Lenses
        => new() {
            { new CameraLens.Perspective(Math.PI / 4), [new(0d, 0d), new(-10d, -10d), new(-10d, 40d)] },
            { new CameraLens.Parallel(1.5d), [new(0d, -1d), new(0d, 4d), new(-10d, -1d), new(-10d, 4d)] },
        };

    [Theory]
    [MemberData(nameof(Lenses), DisableDiscoveryEnumeration = true)]
    public void OnAPlanACameraCoversAWedgeFromItsEyeOrAStripAsWideAsItsWindow(CameraLens lens, Point2d[] corners) {
        CameraView view = new(new CameraPose(new Plane(Point3d.Origin, Vector3d.YAxis, Vector3d.ZAxis), new Point3d(-10d, 0d, 0d), lens),
            new FrustumWindow(-1d, 4d, -2d, 1d, 1d, 50d), new Size(5, 3), default);

        Assert.Equal(toHashSet(corners), toHashSet(view.Footprint(Plane.WorldXY, new Interval(0d, 10d)).ThrowIfFail()));
    }
}
