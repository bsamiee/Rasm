using System.Drawing;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Testing;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Viewport.Cameras;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CameraViewTests {

    // --- [OVERSCAN]

    private static readonly CameraView s_view = new(
        new CameraPose(Plane.WorldXY, new Point3d(0, 0, -10), new CameraLens.Perspective(Math.PI / 4)),
        new FrustumWindow(-1, 4, -2, 1, 1, 50), new Size(5, 3), default);

    [Fact]
    public void OverscanRoundsHalfPixelMarginsOutwardAndKeepsTheOriginalCropRays()
        => Gen.Int[0, 100].Select(Gen.Int[0, 100]).Sample(static (halfWidth, halfHeight) => {
            Size pixels = new(2 * halfWidth + 1, 2 * halfHeight + 1);
            (CameraView padded, Rectangle crop) = (s_view with { Pixels = pixels }).Overscanned(0.5d).ThrowIfFail();
            FrustumWindow source = s_view.Window;
            FrustumWindow expanded = padded.Window;
            double dx = (expanded.Right - expanded.Left) / padded.Pixels.Width;
            double dy = (expanded.Top - expanded.Bottom) / padded.Pixels.Height;

            Assert.Equal(new Rectangle(halfWidth + 1, halfHeight + 1, pixels.Width, pixels.Height), crop);
            Assert.Equal(new Size(crop.Left + crop.Right, crop.Top + crop.Bottom), padded.Pixels);
            Assert.Equal(source.Left, expanded.Left + crop.Left * dx, precision: 12);
            Assert.Equal(source.Right, expanded.Left + crop.Right * dx, precision: 12);
            Assert.Equal(source.Top, expanded.Top - crop.Top * dy, precision: 12);
            Assert.Equal(source.Bottom, expanded.Top - crop.Bottom * dy, precision: 12);
        });

    [Theory]
    [InlineData(int.MaxValue, 1)]
    [InlineData(1, int.MaxValue)]
    public void BothMarginsMustFitAlongsideTheDataWindow(int width, int height)
        => Expect.FailedReason((s_view with { Pixels = new Size(width, height) }).Overscanned(0.25d), RhinoReason.OutOfRange);
}
