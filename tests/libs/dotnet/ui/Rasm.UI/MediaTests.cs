using CsCheck;
using Rasm.Testing;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.UI.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MediaTests {

    // --- [COLORS_AND_RAMPS]

    [Fact]
    public void ColorRampSmoothSteppedMappedAndBandedSampleWithinDeltaEThreshold() {
        ColorRamp.Smooth smooth = new([
            new Stop(new ColorValue.Fixed(Css.Red), Fraction.MinValue),
            new Stop(new ColorValue.Fixed(Css.Blue), Fraction.MaxValue),
        ]);
        Theme theme = CoreStateTests.DefaultTheme();
        RoleStyle style = Cascade.Root(theme, StyleSheet.Empty, StyleRole.Window).Enclosing;
        Func<ColorValue, Option<SKColorF>> resolve = value => theme.Color(value, style);

        Seq<(Fraction At, SKColorF Color)> dense = smooth.Dense(resolve, ColourSpace.Rgb).IfNone(static () => throw new InvalidOperationException());
        Assert.True(dense.Count >= 2);
        foreach (((Fraction At, SKColorF Color) low, (Fraction At, SKColorF Color) high) in dense.Zip(dense.Tail)) {
            Fraction mid = low.At.Midpoint(high.At);
            SKColorF actual = smooth.At(mid).Bind(resolve).IfNone(SKColorF.Empty);
            Unicolour approx = low.Color.ToUnicolour().Mix(high.Color.ToUnicolour(), ColourSpace.Rgb, premultiplyAlpha: false);
            Assert.True(approx.Difference(actual.ToUnicolour(), DeltaE.Ok) <= 0.025d);
        }

        ColorRamp bandedEmpty = smooth.Banded(0);
        Assert.Empty(bandedEmpty.Stops);

        ColorRamp banded4 = smooth.Banded(4);
        Assert.Equal(4, banded4.Stops.Count);
        Assert.Equal(0f, (float)banded4.Stops[0].At, precision: 5);
        Assert.Equal(0.75f, (float)banded4.Stops[3].At, precision: 5);

        ColorRamp.Mapped mapped = new(Colourmaps.Viridis) { Under = Css.Black, Over = Css.White };
        Assert.True(mapped.Stops.Count >= 2);
        Assert.Equal(Some<ColorValue>(new ColorValue.Fixed(Css.Black)), mapped.Valued(-0.5d));
        Assert.Equal(Some<ColorValue>(new ColorValue.Fixed(Css.White)), mapped.Valued(1.5d));
    }

    // --- [EFFECTS_AND_SHADERS]

    [Fact]
    public void FilterFunctionCssFiltersProduceExactPixelResults() {
        Expect.FailedReason(Filter.Css.Validated(FilterFunction.Blur, -1f), UIReason.Range);
        Expect.FailedReason(Filter.Css.Validated(FilterFunction.Grayscale, float.NaN), UIReason.Range);
        Expect.FailedReason(Filter.Css.Validated(FilterFunction.HueRotate, float.PositiveInfinity), UIReason.Range);
        Assert.True(Filter.Css.Validated(FilterFunction.HueRotate, -90f).IsSucc);

        static SKColor ApplyFilter(Filter filter, SKColor source) {
            using SKColorSpace srgb = SKColorSpace.CreateSrgb();
            PaintTarget target = new(srgb, SKRect.Create(4f, 4f), static _ => None, static m => m.Default, static _ => None);
            using SKImageFilter imageFilter = Filter.Chained([filter], target).IfNone(static () => throw new InvalidOperationException());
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
        int expectedLuma = (int)MathF.Round(FilterFunction.s_luma.X * 255f, MidpointRounding.ToEven);
        Assert.InRange(Math.Abs(gray.Red - expectedLuma), 0, 2);
        Assert.InRange(Math.Abs(gray.Green - expectedLuma), 0, 2);
        Assert.InRange(Math.Abs(gray.Blue - expectedLuma), 0, 2);

        SKColor rotated = ApplyFilter(Filter.Css.Validated(FilterFunction.HueRotate, 360f).ThrowIfFail(), new SKColor(180, 70, 40, 255));
        Assert.InRange(Math.Abs(rotated.Red - 180), 0, 2);
        Assert.InRange(Math.Abs(rotated.Green - 70), 0, 2);
        Assert.InRange(Math.Abs(rotated.Blue - 40), 0, 2);
    }

    [Fact]
    public void RuntimeEffectValidatedRejectsSyntaxStrayAndUnboundUniforms() {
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
        Assert.True(valid.Timed);
        Assert.False(valid.Pointing);

        Expect.FailedReason(Filter.Convolve.Validated(new SKSizeI(3, 3), [1f, 2f], 1f, 0f), UIReason.Range);
        Expect.FailedReason(Filter.Convolve.Validated(new SKSizeI(0, 3), [], 1f, 0f), UIReason.Range);
        Assert.True(Filter.Convolve.Validated(new SKSizeI(3, 3), [0f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f], 1f, 0f).IsSucc);

        Assert.NotNull(Blenders.Plus);
        Assert.NotNull(Blenders.PlusDarker);
    }

    // --- [IMAGES_AND_ORIENTATIONS]

    [Fact]
    public void ExifOrientationsAreUnitDeterminantBijectionsOntoShownBounds() {
        Seq<SKEncodedOrigin> origins = [
            SKEncodedOrigin.TopLeft, SKEncodedOrigin.TopRight, SKEncodedOrigin.BottomRight, SKEncodedOrigin.BottomLeft,
            SKEncodedOrigin.LeftTop, SKEncodedOrigin.RightTop, SKEncodedOrigin.RightBottom, SKEncodedOrigin.LeftBottom,
        ];

        Gen.Int[1, 500].Select(Gen.Int[1, 500]).Sample((width, height) => {
            SKSizeI stored = new(width, height);
            SKPoint[] corners = [new(0f, 0f), new(width, 0f), new(width, height), new(0f, height)];
            foreach (SKEncodedOrigin origin in origins) {
                (SKSizeI shown, SKMatrix matrix) = ImageSource.Encoded.Oriented(origin, stored);
                float det = (matrix.ScaleX * matrix.ScaleY) - (matrix.SkewX * matrix.SkewY);
                Assert.Equal(1f, MathF.Abs(det), precision: 5);

                SKRect mapped = matrix.MapRect(SKRect.Create(width, height));
                Assert.Equal(0f, mapped.Left, precision: 3);
                Assert.Equal(0f, mapped.Top, precision: 3);
                Assert.Equal(shown.Width, mapped.Width, precision: 3);
                Assert.Equal(shown.Height, mapped.Height, precision: 3);

                Assert.True(matrix.TryInvert(out SKMatrix inverse));
                foreach (SKPoint corner in corners) {
                    SKPoint roundTripped = inverse.MapPoint(matrix.MapPoint(corner));
                    Assert.Equal(corner.X, roundTripped.X, precision: 3);
                    Assert.Equal(corner.Y, roundTripped.Y, precision: 3);
                }
            }
        });
    }

    [Fact]
    public void ImageFitMappingHandlesZeroSizedSourceRectWithoutNaNOrInfinity() {
        SKRect normal = SKRect.Create(10f, 20f, 100f, 50f);
        SKMatrix zeroWidth = ImageFit.Mapping(SKRect.Create(0f, 0f, 0f, 50f), normal);
        SKMatrix zeroHeight = ImageFit.Mapping(SKRect.Create(0f, 0f, 100f, 0f), normal);
        SKMatrix empty = ImageFit.Mapping(SKRect.Empty, SKRect.Empty);

        foreach (SKMatrix matrix in new[] { zeroWidth, zeroHeight, empty }) {
            Assert.True(float.IsFinite(matrix.ScaleX));
            Assert.True(float.IsFinite(matrix.ScaleY));
            Assert.True(float.IsFinite(matrix.TransX));
            Assert.True(float.IsFinite(matrix.TransY));
        }
    }

    // --- [SHAPES_CORNERS_AND_STROKES]

    [Fact]
    public void ShapeOutlinedRejectsInvalidAndOneDimensionalPathsAndCornersComputeConcentricRadii() {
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

    [Fact]
    public void PathEffectValidatorsEnforceDashStampAndCornerContracts() {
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
        Expect.FailedReason(PathEffect.Stamp.Validated(dot, 0f), UIReason.Range);
        Expect.FailedReason(PathEffect.Corner.Validated(0f), UIReason.Range);
        Assert.True(PathEffect.Stamp.Validated(dot, 4f).IsSucc);
        Assert.True(PathEffect.Corner.Validated(3f).IsSucc);
    }

    [Fact]
    public void MaterialsBuildAllGradientShapesAndNoiseShadersHeadlessly() {
        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        Theme theme = CoreStateTests.DefaultTheme();
        RoleStyle style = Cascade.Root(theme, StyleSheet.Empty, StyleRole.Window).Enclosing;
        PaintTarget target = new(
            srgb,
            SKRect.Create(0f, 0f, 64f, 64f),
            value => theme.Color(value, style),
            static m => m.Default,
            static _ => None);

        ColorRamp ramp = new ColorRamp.Smooth([
            new Stop(new ColorValue.Fixed(Css.Red), Fraction.MinValue),
            new Stop(new ColorValue.Fixed(Css.Blue), Fraction.MaxValue),
        ]);
        Seq<GradientShape> shapes = [
            new GradientShape.Linear(45f),
            new GradientShape.Radial(UnitPoint.Center),
            new GradientShape.Sweep(UnitPoint.Center, 0f),
            new GradientShape.Conical(UnitPoint.Start, Fraction.MinValue, UnitPoint.Center, Fraction.MaxValue),
        ];
        foreach (GradientShape shape in shapes) {
            using SKShader shader = new Material.Gradient(ramp, shape).Shader(target).IfNone(static () => throw new InvalidOperationException());
            Assert.NotNull(shader);
        }

        using SKShader fractal = new Material.Noise(0.1f, 2).Shader(target).IfNone(static () => throw new InvalidOperationException());
        using SKShader turbulent = new Material.Noise(0.1f, 2) { Turbulent = true }.Shader(target).IfNone(static () => throw new InvalidOperationException());
        Assert.NotNull(fractal);
        Assert.NotNull(turbulent);
    }
}
