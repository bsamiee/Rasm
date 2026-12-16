using Rasm.UI.Media;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ImageSourceTests {

    // --- [ORIENTATIONS]

    [Theory]
    [InlineData(SKEncodedOrigin.TopLeft, 3, 2, new[] { 0, 1, 2, 3 })]
    [InlineData(SKEncodedOrigin.TopRight, 3, 2, new[] { 1, 0, 3, 2 })]
    [InlineData(SKEncodedOrigin.BottomRight, 3, 2, new[] { 2, 3, 0, 1 })]
    [InlineData(SKEncodedOrigin.BottomLeft, 3, 2, new[] { 3, 2, 1, 0 })]
    [InlineData(SKEncodedOrigin.LeftTop, 2, 3, new[] { 0, 3, 2, 1 })]
    [InlineData(SKEncodedOrigin.RightTop, 2, 3, new[] { 1, 2, 3, 0 })]
    [InlineData(SKEncodedOrigin.RightBottom, 2, 3, new[] { 2, 1, 0, 3 })]
    [InlineData(SKEncodedOrigin.LeftBottom, 2, 3, new[] { 3, 0, 1, 2 })]
    public void EncodedOrientedMapsStoredCornersToTheirSpecifiedDisplayedCorners(SKEncodedOrigin origin, int width, int height, int[] order) {
        SKPoint[] stored = [new(0f, 0f), new(3f, 0f), new(3f, 2f), new(0f, 2f)];
        SKPoint[] displayed = [new(0f, 0f), new(width, 0f), new(width, height), new(0f, height)];

        (SKSizeI shown, SKMatrix matrix) = ImageSource.Encoded.Oriented(origin, new SKSizeI(3, 2));

        Assert.Equal(new SKSizeI(width, height), shown);
        Assert.Equal(order.Select(index => displayed[index]), stored.Select(matrix.MapPoint));
    }

    // --- [FIT]

    [Fact]
    public void ImageFitMappingHandlesZeroSizedSourceRectWithoutNaNOrInfinity() {
        SKRect normal = SKRect.Create(10f, 20f, 100f, 50f);
        Seq<SKMatrix> matrices = [
            ImageFit.Mapping(SKRect.Create(0f, 0f, 0f, 50f), normal),
            ImageFit.Mapping(SKRect.Create(0f, 0f, 100f, 0f), normal),
            ImageFit.Mapping(SKRect.Empty, SKRect.Empty),
        ];

        Assert.All(matrices, static matrix => {
            Assert.True(float.IsFinite(matrix.ScaleX));
            Assert.True(float.IsFinite(matrix.ScaleY));
            Assert.True(float.IsFinite(matrix.TransX));
            Assert.True(float.IsFinite(matrix.TransY));
        });
    }
}
