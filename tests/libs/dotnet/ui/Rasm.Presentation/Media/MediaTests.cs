using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Rasm.Presentation.Media;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Tests.Rendering;
using SkiaSharp;
using UnitsNet;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Presentation.Tests.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MediaTests(RasterFixture raster) {

    // --- [SHAPES]

    [Theory]
    [InlineData("M 0 0")]
    [InlineData("M nonsense")]
    public void AnOutlineRefusesAPathWithNothingToDraw(string path) => Expect.FailedReason(Shape.Outlined.Validated(path), PresentationReason.Unreadable);

    [Theory]
    [InlineData(0f, 1f)]
    [InlineData(24f, -1f)]
    public void AnIconCannotUseAnEmptyGridOrNegativeStem(float grid, float stem) => Expect.FailedReason(IconSet.Validated(grid, stem), PresentationReason.Range);

    [Theory]
    [InlineData(-1f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    public void ACornerRefusesAnInvalidRadius(float radius) => Expect.FailedReason(Corners.Validated(0f, 0f, radius, 0f), PresentationReason.Range);

    // --- [SHADERS]

    public static TheoryData<string, HashMap<string, ColorValue>, HashMap<string, Material>, PresentationReason> InvalidShaders
        => new() {
            { "half4 main(", [], [], PresentationReason.Refused },
            { "half4 main(float2 p) { return half4(1.0); }", HashMap<string, ColorValue>(("stray", new ColorValue.Fixed(Css.Red))), [], PresentationReason.Missing },
            { "uniform float missing; half4 main(float2 p) { return half4(missing); }", [], [], PresentationReason.Missing },
            { "uniform shader child; half4 main(float2 p) { return child.eval(p); }", [], [], PresentationReason.Missing },
            { "uniform colorFilter child; half4 main(float2 p) { return child.eval(half4(p, 0.0, 1.0)); }",
                [], HashMap<string, Material>(("child", new Material.Solid(new ColorValue.Fixed(Css.Red)))), PresentationReason.Refused },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(InvalidShaders))]
    public void AShaderRefusesSyntaxErrorsAndInvalidBindings(string shader, HashMap<string, ColorValue> colors, HashMap<string, Material> children, PresentationReason reason)
        => Expect.FailedReason(Material.Drawn.Validated(shader, colors: colors, children: children), reason);

    [Fact]
    public void AShaderLengthUniformUsesTheResolvedLocalPoints() {
        using SKColorFilter grade = SKColorFilter.CreateBlendMode(SKColors.Lime, SKBlendMode.Plus);
        Material.Drawn band = Material.Drawn.Validated("""
            uniform float bandWidth;
            uniform colorFilter grade;
            half4 main(float2 p) {
                return grade.eval(p.x < bandWidth ? half4(1, 0, 0, 1) : half4(0, 0, 1, 1));
            }
            """, lengths: HashMap(("bandWidth", StyleLength.Stroke)), nativeChildren: HashMap<string, SKRuntimeEffectChild>((nameof(grade), grade))).ThrowIfFail();
        View banded = new View.Layers {
            Style = RasterFixture.Styled(ViewStyle.Unpainted with { Fills = Seq<Material>(band), Lengths = [(StyleLength.Stroke, new Metric.Points(11f))] }),
        }.Grown();
        using SKImage image = raster.Composed(banded, SKRect.Create(40f, 24f)).Image(raster.Format, 2f).Run();
        using SKPixmap pixels = image.PeekPixels();

        Assert.Equal(SKColors.Yellow, pixels.GetPixelColor(20, 24));
        Assert.Equal(SKColors.Cyan, pixels.GetPixelColor(24, 24));
    }

    // --- [CONVOLUTION]

    public static TheoryData<SKSizeI, float[]> InvalidKernels
        => new() {
            { new SKSizeI(2, 3), [1f, 2f] },
            { new SKSizeI(0, 3), [] },
            { new SKSizeI(3, 0), [] },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(InvalidKernels))]
    public void AConvolutionRefusesAMissingOrIncompleteKernel(SKSizeI size, float[] weights) => Expect.FailedReason(Filter.Convolve.Validated(size, toSeq(weights), 1f, 0f), PresentationReason.Range);

    // --- [STROKES]

    [Theory]
    [InlineData(new float[] { })]
    [InlineData(new[] { 4f })]
    [InlineData(new[] { 4f, 2f, 1f })]
    [InlineData(new[] { 0f, 0f })]
    [InlineData(new[] { 4f, -2f })]
    [InlineData(new[] { 4f, float.NaN })]
    [InlineData(new[] { 4f, float.PositiveInfinity })]
    public void ADashRefusesAnUnusableRhythm(float[] beats) => Expect.FailedReason(PathEffect.Dash.Validated(toSeq(beats)), PresentationReason.Range);

    [Fact]
    public void ADottedStrokeCanHaveZeroLengthMarksWithPositiveGaps() => Assert.Equal<float>([0f, 4f], PathEffect.Dash.Validated([0f, 4f]).ThrowIfFail().Rhythm);

    // --- [FILTERS]

    public static TheoryData<FilterFunction, float> InvalidAmounts
        => new() {
            { FilterFunction.Blur, -1f },
            { FilterFunction.Grayscale, float.NaN },
            { FilterFunction.HueRotate, float.PositiveInfinity },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(InvalidAmounts))]
    public void ACssFilterRefusesAnAmountOutsideItsDomain(FilterFunction filter, float amount) => Expect.FailedReason(Filter.Css.Validated(filter, amount), PresentationReason.Range);

    [Fact]
    public void BrightnessAfterInversionScalesTheComplementOfEachChannel()
        => Gen.Byte.Select(Gen.Byte, Gen.Byte, Gen.Int[1, 7]).Sample((red, green, blue, eighths) => {
            float gain = eighths / 8f;
            Seq<Filter> filters = [
                Filter.Css.Validated(FilterFunction.Invert, 1f).ThrowIfFail(),
                Filter.Css.Validated(FilterFunction.Brightness, gain).ThrowIfFail(),
            ];
            SKRect bounds = SKRect.Create(32f, 24f);
            using ImageSource.Still unfiltered = new(Snapshots.Draw(raster.Format.WithSize(SKRectI.Round(bounds).Size),
                canvas => canvas.Clear(new SKColor(red, green, blue))));
            View view = new View.Image(unfiltered) { Style = RasterFixture.Styled(ViewStyle.Unpainted with { Filters = filters }) }.Grown();
            using SKImage image = raster.Composed(view, bounds).Image(raster.Format, 1f).Run();
            using SKPixmap pixels = image.PeekPixels();
            SKColor actual = pixels.GetPixelColor(16, 12);

            Vector3 complement = new Vector3(byte.MaxValue) - new Vector3(red, green, blue);
            Expect.Close(new Vector4(complement * gain, byte.MaxValue), new Vector4(actual.Red, actual.Green, actual.Blue, actual.Alpha), 2d);
        }, iter: 32, threads: 1);

    [Fact]
    public void ASpotLightIlluminatesTheConeAndLeavesDistantPixelsDark() {
        SKRect bounds = SKRect.Create(32f, 32f);
        using ImageSource.Still source = new(Snapshots.Draw(raster.Format.WithSize(SKRectI.Round(bounds).Size), static canvas => canvas.Clear(SKColors.White)));
        LightSource.Spot light = new(new SKPoint3(16f, 16f, 16f), new SKPoint3(16f, 16f, 0f), 1f, Angle.FromDegrees(12d));
        Filter.Lit filter = new(light, new Reflection.Diffuse(1f), new ColorValue.Fixed(Css.White), 1f);
        View view = new View.Image(source) { Style = RasterFixture.Styled(ViewStyle.Unpainted with { Filters = Seq<Filter>(filter) }) }.Grown();
        using SKImage image = raster.Composed(view, bounds).Image(raster.Format, 1f).Run();
        using SKPixmap pixels = image.PeekPixels();

        Assert.InRange(pixels.GetPixelColor(16, 16).Red, (byte)240, byte.MaxValue);
        Assert.InRange(pixels.GetPixelColor(7, 16).Red, byte.MinValue, (byte)8);
    }

    // --- [DECODING]

    [Fact]
    public void ATruncatedImageHeaderIsRefusedAsUnreadable() {
        using SKData truncated = SKData.CreateCopy([137, 80, 78, 71, 13, 10, 26, 10]);

        Expect.FailedReason(ImageSource.Encoded.Validated(truncated), PresentationReason.Unreadable);
    }
}
