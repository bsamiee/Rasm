using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Testing;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Viewport;

public sealed class OverscanTests {
    private static readonly CameraView s_view = new(
        new CameraPose(Plane.WorldXY, new Point3d(0, 0, -10), new CameraLens.Perspective(Math.PI / 4)),
        new FrustumWindow(-1, 4, -2, 1, 1, 50), new Size(5, 3), default);

    [Fact]
    public void HalfPixelMarginsRoundOutwardWithoutRecenteringAnOffAxisProjection() {
        (CameraView padded, Rectangle data) = s_view.Overscanned(0.5).ThrowIfFail();

        Assert.Equal(new Rectangle(3, 2, 5, 3), data);
        Assert.Equal(new Size(11, 7), padded.Pixels);
        Assert.Equal(new FrustumWindow(-4, 7, -4, 3, 1, 50), padded.Window);
    }

    [Theory]
    [InlineData(int.MaxValue, 1)]
    [InlineData(1, int.MaxValue)]
    public void BothMarginsMustFitAlongsideTheDataWindow(int width, int height)
        => Expect.FailedReason((s_view with { Pixels = new Size(width, height) }).Overscanned(0.25), RhinoReason.OutOfRange);
}
