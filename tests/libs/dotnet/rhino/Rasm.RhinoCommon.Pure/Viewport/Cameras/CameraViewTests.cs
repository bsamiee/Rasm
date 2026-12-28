using System.Drawing;
using CsCheck;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Testing;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Viewport.Cameras;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CameraViewTests {

    private static readonly CameraView s_view = new(
        new CameraPose(Plane.WorldXY, new Point3d(0, 0, -10), new CameraLens.Perspective(Math.PI / 4)),
        new FrustumWindow(-1, 4, -2, 1, 1, 50), new(5, 3), default);
    private static readonly Tolerances s_tolerances = Tolerances.Validated(1e-6d, 1e-6d, 1e-6d).ThrowIfFail();

    [Fact]
    public void MovingPerspectiveClipPlanesPreservesTheFrameOnlyWhenAllFourRaysMatch() {
        CameraView refitted = s_view with { Window = new FrustumWindow(-2, 8, -4, 2, 2, 100) };
        Assert.True(s_view.SameFraming(refitted));
        Assert.False(s_view.SameProjection(refitted));
        Assert.False(s_view.SameFraming(refitted with { Window = refitted.Window with { Left = -1, Right = 9 } }));
        Assert.False(s_view.SameFraming(refitted with { Window = refitted.Window with { Top = 3 } }));
        Assert.False(s_view.SameFraming(refitted with { Pixels = new(10, 6) }));
        Assert.True(s_view.SameProjection(s_view with { Window = s_view.Window with { Left = double.BitIncrement(s_view.Window.Left) } }));
    }

    [Fact]
    public void ParallelFramingPreservesWorldExtentsAndReflectionWhenDepthChanges() {
        CameraView plan = s_view with { Pose = s_view.Pose with { Lens = new CameraLens.Parallel(2) } };
        CameraView clipped = plan with { Window = plan.Window with { Near = 2, Far = 100 } };
        Assert.True(plan.SameFraming(clipped));
        Assert.False(plan.SameProjection(clipped));
        Assert.False(plan.SameFraming(clipped with { Pose = plan.Pose with { Lens = new CameraLens.Parallel(2, Reflected: true) } }));
        Assert.False(plan.SameFraming(clipped with { Window = new FrustumWindow(-2, 8, -4, 2, 2, 100) }));
    }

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

    [Fact]
    public void SizingToTheCurrentPictureKeepsAStretchedWindowAndConformingIsIdempotent() {
        CameraView stretched = s_view with { Pixels = new(10, 3) };
        Assert.Equal(stretched, stretched.Sized(stretched.Pixels).ThrowIfFail());
        Assert.Equal(stretched, stretched.Conformed(stretched).ThrowIfFail());
        Assert.Equal(new FrustumWindow(-3.5d, 6.5d, -2d, 1d, 1d, 50d), s_view.Sized(stretched.Pixels).ThrowIfFail().Window);
    }

    [Fact]
    public void ASubjectKeptInTheShotStaysInsideEveryFormatAroundTheSameCenter()
        => Gen.Float[0f, 1f].Array[4].Select(Gen.Int[1, 4_000], Gen.Int[1, 4_000]).Sample(static (edges, width, height) => {
            UnitRect kept = new(UnitPoint.Clamped(new(float.Min(edges[0], edges[1]), float.Min(edges[2], edges[3]))),
                UnitPoint.Clamped(new(float.Max(edges[0], edges[1]), float.Max(edges[2], edges[3]))));
            FrustumWindow source = s_view.Window;

            FrustumWindow sized = s_view.Sized(new System.Drawing.Size(width, height), kept).ThrowIfFail().Window;

            Seq(kept.Low.X, kept.High.X).Iter(x => Assert.InRange(double.Lerp(source.Left, source.Right, (float)x), sized.Left - 1e-6, sized.Right + 1e-6));
            Seq(kept.Low.Y, kept.High.Y).Iter(y => Assert.InRange(double.Lerp(source.Top, source.Bottom, (float)y), sized.Bottom - 1e-6, sized.Top + 1e-6));
            Assert.Equal(source.Left + source.Right, sized.Left + sized.Right, 1e-6 * sized.Width);
            Assert.Equal((double)width / height, sized.Aspect, 1e-6 * width / height);
        });

    [Theory]
    [InlineData(0, 3)]
    [InlineData(5, -1)]
    public void SizingToAPictureWithoutPixelsIsRefusedRatherThanThrown(int width, int height) => Expect.FailedReason(s_view.Sized(new System.Drawing.Size(width, height)), RhinoReason.OutOfRange);
}
