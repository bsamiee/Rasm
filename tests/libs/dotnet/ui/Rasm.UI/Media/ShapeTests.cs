using Rasm.Testing;
using Rasm.UI.Media;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ShapeTests {

    [Fact]
    public void OutlinedRejectsUnreadableAndPointPathsAndCornersComputeConcentricRadii() {
        Expect.FailedReason(Shape.Outlined.Validated("M 0 0"), UIReason.Unreadable);
        Expect.FailedReason(Shape.Outlined.Validated(""), UIReason.Unreadable);
        Assert.True(Shape.Outlined.Validated("M 5 12 h 14").IsSucc);
        Shape.Outlined triangle = Shape.Outlined.Validated("M 0 0 L 10 0 L 5 10 Z").ThrowIfFail();
        Assert.False(string.IsNullOrEmpty(triangle.PathData));

        Expect.FailedReason(IconSet.Validated(0f, 1f), UIReason.Range);
        Expect.FailedReason(IconSet.Validated(24f, -1f), UIReason.Range);

        Expect.FailedReason(Corners.Validated(-1f, 0f, 0f, 0f), UIReason.Range);
        Corners outer = Corners.Validated(16f, 16f, 16f, 16f).ThrowIfFail();
        Assert.Equal(Some(16f), outer.Uniform);

        Corners inner = outer.Within(SKRect.Create(0f, 0f, 100f, 100f), SKRect.Create(6f, 4f, 88f, 92f));
        Assert.Equal(10f, inner.TopLeft, precision: 3);
        Assert.Equal(10f, inner.TopRight, precision: 3);

        Corners fitted = outer.Fitted(new SKSize(10f, 10f));
        Assert.True(fitted.TopLeft <= 5.01f);
    }
}
