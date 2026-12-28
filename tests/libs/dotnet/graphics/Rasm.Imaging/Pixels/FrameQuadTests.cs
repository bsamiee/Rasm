using System.Numerics;
using CsCheck;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Pixels;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FrameQuadTests {
    [Fact]
    public void AProjectedFrameCenterFallsAtTheIntersectionOfItsDiagonals()
        => Gen.Int[2, 80].Select(Gen.Int[2, 80]).Sample(static sample => {
            (int top, int bottom) = sample;
            Vector2 origin = new(120f, -80f);
            FrameQuad frame = FrameQuad.Validated(origin + new Vector2(-top, 0f), origin + new Vector2(top, 0f),
                origin + new Vector2(bottom, 100f), origin + new Vector2(-bottom, 100f)).ThrowIfFail();
            Vector4 center = Vector4.Transform(new Vector4(0.5f, 0.5f, 0f, 1f), frame.Homography);

            Assert.Equal(origin.X, center.X / center.W, 1e-3f);
            Assert.Equal(origin.Y + 100f * top / (top + bottom), center.Y / center.W, 1e-3f);
        });

    [Fact]
    public void MarkingOneCornerAPixelAwayKeepsTheProportionsOfAWallSeenFromTheSide() {
        PixelExtent picture = PixelExtent.Validated(1200, 900).ThrowIfFail();
        FrameQuad wall = FrameQuad.Validated(new(240f, 270f), new(701f, 350f), new(700f, 550f), new(240f, 630f)).ThrowIfFail();

        Assert.Equal(2.5f, PictureRegion.Straightened(wall, picture).Proportion, 0.025f);
    }

    [Fact]
    public void CrossingTheFrameEdgesCannotFoldThePictureInTwo() => Expect.FailedReason(FrameQuad.Validated(new(0f, 0f), new(10f, 0f), new(0f, 10f), new(10f, 10f)), ImagingReason.Degenerate);
}
