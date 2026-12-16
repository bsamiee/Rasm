using Rasm.Testing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using SkiaSharp;
using UnitsNet;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.UI.Tests.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MediaTests {

    // --- [SHAPE]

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

    // --- [MATERIAL]

    [Fact]
    public void DrawnValidatedRejectsSyntaxStrayAndUnboundUniformsAndConvolveRejectsMisshapenKernels() {
        Expect.FailedReason(Material.Drawn.Validated("this is not valid sksl"), UIReason.Refused);
        Expect.FailedReason(
            Material.Drawn.Validated("half4 main(float2 p) { return half4(1.0); }", colors: HashMap<string, ColorValue>(("stray", new ColorValue.Fixed(Css.Red)))),
            UIReason.Missing);
        Expect.FailedReason(
            Material.Drawn.Validated("uniform float missing; half4 main(float2 p) { return half4(missing); }"),
            UIReason.Missing);

        Material.Drawn valid = Material.Drawn.Validated(
            "uniform float2 size; uniform float time; layout(color) uniform half4 tint; half4 main(float2 p) { return tint; }",
            colors: HashMap<string, ColorValue>(("tint", new ColorValue.Fixed(Css.White)))).ThrowIfFail();
        Assert.True(valid.Inputs.Timed);
        Assert.False(valid.Inputs.Pointing);

        Expect.FailedReason(Filter.Convolve.Validated(new SKSizeI(3, 3), [1f, 2f], 1f, 0f), UIReason.Range);
        Expect.FailedReason(Filter.Convolve.Validated(new SKSizeI(0, 3), [], 1f, 0f), UIReason.Range);
        Assert.True(Filter.Convolve.Validated(new SKSizeI(3, 3), [0f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f], 1f, 0f).IsSucc);
    }

    // --- [PATH_EFFECT]

    [Fact]
    public void ValidatorsEnforceDashStampAndCornerContracts() {
        Expect.FailedReason(PathEffect.Dash.Validated([]), UIReason.Range);
        Expect.FailedReason(PathEffect.Dash.Validated([4f]), UIReason.Range);
        Expect.FailedReason(PathEffect.Dash.Validated([4f, 2f, 1f]), UIReason.Range);
        Expect.FailedReason(PathEffect.Dash.Validated([0f, 0f]), UIReason.Range);
        Expect.FailedReason(PathEffect.Dash.Validated([4f, -2f]), UIReason.Range);

        PathEffect.Dash dash = PathEffect.Dash.Validated([4f, 2f]).ThrowIfFail() with { Drift = 1f };
        Assert.True(dash.Timed);
        Assert.True(new Stroke(new ColorValue.Fixed(Css.Black)) { Patterns = [[dash]] }.Timed);
        Assert.False(new Stroke(new ColorValue.Fixed(Css.Black)) { Patterns = [[dash with { Drift = 0f }]] }.Timed);

        Shape.Outlined dot = Shape.Outlined.Validated("M 0 0 L 2 0 L 2 2 L 0 2 Z").ThrowIfFail();
        Expect.FailedReason(Factor.Validated(0f).Map(advance => new PathEffect.Stamp(dot, advance)), UIReason.Range);
        Expect.FailedReason(Factor.Validated(0f).Map(static radius => new PathEffect.Corner(radius)), UIReason.Range);
        Assert.True(Factor.Validated(4f).Map(advance => new PathEffect.Stamp(dot, advance)).IsSucc);
        Assert.True(Factor.Validated(3f).Map(static radius => new PathEffect.Corner(radius)).IsSucc);
    }

    // --- [FILTER]

    [Fact]
    public void CssValidatesAmountsAndProducesExactPixelResults() {
        Expect.FailedReason(Filter.Css.Validated(FilterFunction.Blur, -1f), UIReason.Range);
        Expect.FailedReason(Filter.Css.Validated(FilterFunction.Grayscale, float.NaN), UIReason.Range);
        Expect.FailedReason(Filter.Css.Validated(FilterFunction.HueRotate, float.PositiveInfinity), UIReason.Range);
        Assert.True(Filter.Css.Validated(FilterFunction.HueRotate, -90f).IsSucc);

        static SKColor ApplyFilter(Filter filter, SKColor source) {
            using SKColorSpace srgb = SKColorSpace.CreateSrgb();
            PaintTarget target = new(SKRect.Create(4f, 4f), static _ => None, static _ => 0f, static _ => None);
            using SKImageFilter imageFilter = Filter.Chained([filter], target, SKRect.Create(4f, 4f)).IfNone(static () => throw new InvalidOperationException());
            using SKSurface surface = SKSurface.Create(new SKImageInfo(4, 4, SKColorType.Rgba8888, SKAlphaType.Premul, srgb));
            using SKPaint paint = new() { Color = source, ImageFilter = imageFilter };
            surface.Canvas.Clear(SKColors.Transparent);
            surface.Canvas.DrawRect(SKRect.Create(4f, 4f), paint);
            using SKPixmap pixmap = surface.PeekPixels();
            return pixmap.GetPixelColor(2, 2);
        }

        SKColor inverted = ApplyFilter(Filter.Css.Validated(FilterFunction.Invert, 1f).ThrowIfFail(), new SKColor(51, 102, 204, 255));
        Assert.InRange(Math.Abs(inverted.Red - 204), 0, 2);
        Assert.InRange(Math.Abs(inverted.Green - 153), 0, 2);
        Assert.InRange(Math.Abs(inverted.Blue - 51), 0, 2);

        SKColor darkened = ApplyFilter(Filter.Css.Validated(FilterFunction.Brightness, 0f).ThrowIfFail(), new SKColor(200, 150, 100, 255));
        Assert.Equal(0, darkened.Red);
        Assert.Equal(0, darkened.Green);
        Assert.Equal(0, darkened.Blue);

        SKColor gray = ApplyFilter(Filter.Css.Validated(FilterFunction.Grayscale, 1f).ThrowIfFail(), new SKColor(255, 0, 0, 255));
        Assert.InRange(Math.Abs(gray.Red - 54), 0, 2);
        Assert.InRange(Math.Abs(gray.Green - 54), 0, 2);
        Assert.InRange(Math.Abs(gray.Blue - 54), 0, 2);

        SKColor rotated = ApplyFilter(Filter.Css.Validated(FilterFunction.HueRotate, 360f).ThrowIfFail(), new SKColor(180, 70, 40, 255));
        Assert.InRange(Math.Abs(rotated.Red - 180), 0, 2);
        Assert.InRange(Math.Abs(rotated.Green - 70), 0, 2);
        Assert.InRange(Math.Abs(rotated.Blue - 40), 0, 2);
    }

    // --- [LIGHTING]

    [Fact]
    public void LitLowersEveryLightSourceAndReflectionAndSpotLightsOnlyInsideItsCone() {
        static SKColor Lit(LightSource source, Reflection surface, int x, int y) {
            using SKColorSpace srgb = SKColorSpace.CreateSrgb();
            PaintTarget target = new(SKRect.Create(16f, 16f), static _ => Some(new SKColorF(1f, 1f, 1f, 1f)), static _ => 0f, static _ => None);
            using SKImageFilter imageFilter = Filter.Chained([new Filter.Lit(source, surface, new ColorValue.Fixed(Css.White), 1f)], target, SKRect.Create(16f, 16f))
                .IfNone(static () => throw new InvalidOperationException());
            using SKSurface drawn = SKSurface.Create(new SKImageInfo(16, 16, SKColorType.Rgba8888, SKAlphaType.Premul, srgb));
            using SKPaint paint = new() { Color = SKColors.White, ImageFilter = imageFilter };
            drawn.Canvas.Clear(SKColors.Transparent);
            drawn.Canvas.DrawRect(SKRect.Create(16f, 16f), paint);
            using SKPixmap pixmap = drawn.PeekPixels();
            return pixmap.GetPixelColor(x, y);
        }

        LightSource.Spot spot = new(new SKPoint3(8f, 8f, 16f), new SKPoint3(8f, 8f, 0f), 1f, Angle.FromDegrees(10d));
        Seq<LightSource> sources = [new LightSource.Distant(Angle.Zero, Angle.FromDegrees(90d)), new LightSource.Point(new SKPoint3(8f, 8f, 4f)), spot];
        Seq<Reflection> surfaces = [new Reflection.Diffuse(1f), new Reflection.Specular(1f, 1f)];

        Assert.All(sources.Bind(source => surfaces.Map(surface => Lit(source, surface, 8, 8))), static lit => Assert.InRange(lit.Red, (byte)200, byte.MaxValue));
        Assert.InRange(Lit(spot, new Reflection.Diffuse(1f), 2, 2).Red, byte.MinValue, (byte)20);
    }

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
