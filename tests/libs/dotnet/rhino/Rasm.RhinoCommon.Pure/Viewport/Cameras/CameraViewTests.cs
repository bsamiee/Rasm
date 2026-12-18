using System.Drawing;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Testing;
using Rasm.UI.Editing.Values;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Viewport.Cameras;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CameraViewTests {

    private static readonly CameraView s_view = new(
        new CameraPose(Plane.WorldXY, new Point3d(0, 0, -10), new CameraLens.Perspective(Math.PI / 4)),
        new FrustumWindow(-1, 4, -2, 1, 1, 50), new(5, 3), default);
    private static readonly Tolerances s_tolerances = Tolerances.Validated(1e-6d, 1e-6d, 1e-6d).ThrowIfFail();

    [Fact]
    public void OverscanRoundsHalfPixelMarginsOutwardAndKeepsTheOriginalCropRays()
        => Gen.Int[0, 100].Select(Gen.Int[0, 100]).Sample(static (halfWidth, halfHeight) => {
            System.Drawing.Size pixels = new(2 * halfWidth + 1, 2 * halfHeight + 1);
            CameraView original = s_view with { Pixels = pixels };
            (CameraView padded, Rectangle crop) = original.Overscanned(0.5d).ThrowIfFail();
            FrustumWindow source = s_view.Window;
            FrustumWindow expanded = padded.Window;
            double dx = (expanded.Right - expanded.Left) / padded.Pixels.Width;
            double dy = (expanded.Top - expanded.Bottom) / padded.Pixels.Height;

            Assert.Equal(new Rectangle(halfWidth + 1, halfHeight + 1, pixels.Width, pixels.Height), crop);
            Assert.Equal(new System.Drawing.Size(crop.Left + crop.Right, crop.Top + crop.Bottom), padded.Pixels);
            Assert.Equal(source.Left, expanded.Left + crop.Left * dx, precision: 12);
            Assert.Equal(source.Right, expanded.Left + crop.Right * dx, precision: 12);
            Assert.Equal(source.Top, expanded.Top - crop.Top * dy, precision: 12);
            Assert.Equal(source.Bottom, expanded.Top - crop.Bottom * dy, precision: 12);
            UnitRect visible = padded.VisibleWindow(original, s_tolerances).ToFin(Fault.Of(RhinoReason.Missing, crop)).ThrowIfFail();
            Assert.Equal((float)crop.Left / padded.Pixels.Width, (float)visible.Low.X, precision: 6);
            Assert.Equal((float)crop.Right / padded.Pixels.Width, (float)visible.High.X, precision: 6);
            Assert.Equal((float)crop.Top / padded.Pixels.Height, (float)visible.Low.Y, precision: 6);
            Assert.Equal((float)crop.Bottom / padded.Pixels.Height, (float)visible.High.Y, precision: 6);
            Assert.Equal(Some(new UnitRect(UnitPoint.Start, UnitPoint.BottomTrailing)), original.VisibleWindow(padded, s_tolerances));
        });

    [Theory]
    [InlineData(int.MaxValue, 1)]
    [InlineData(1, int.MaxValue)]
    public void BothMarginsMustFitAlongsideTheDataWindow(int width, int height) => Expect.FailedReason((s_view with { Pixels = new(width, height) }).Overscanned(0.25d), RhinoReason.OutOfRange);

    [Theory]
    [InlineData(0, 3)]
    [InlineData(5, -1)]
    public void SizingToAPictureWithoutPixelsIsRefusedRatherThanThrown(int width, int height) => Expect.FailedReason(s_view.Sized(new System.Drawing.Size(width, height)), RhinoReason.OutOfRange);
}
