using System.Numerics;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Patterns;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GridPatternTests {
    [Fact]
    public void ASubnormalBrickPitchCannotIndexThePicture() {
        Matrix3x2 rowless = new(1f, 0f, 0f, 0f, 0f, 0f);
        PixelExtent extent = PixelExtent.Validated(64, 64).ThrowIfFail();
        BrickPattern normal = new(1.2e-38f, 16f, 0.5f, 2, 1f, 0, 0.05f, 0.02f);

        _ = Expect.FailedReason((normal with { RowHeight = 1e-38f }).Fitted(rowless, extent), ImagingReason.Range);
        Assert.Equal(normal, normal.Fitted(rowless, extent).ThrowIfFail());
    }
}
