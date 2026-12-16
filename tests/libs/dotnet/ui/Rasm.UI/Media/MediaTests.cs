using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Rendering;
using SkiaSharp;
using UnitsNet;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.UI.Tests.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MediaTests(RasterFixture raster) {

    // --- [SHAPES]

    [Theory]
    [InlineData("M 0 0")]
    [InlineData("M nonsense")]
    public void AnOutlineRefusesAPathWithNothingToDraw(string path)
        => Expect.FailedReason(Shape.Outlined.Validated(path), UIReason.Unreadable);

    [Theory]
    [InlineData(0f, 1f)]
    [InlineData(24f, -1f)]
    public void AnIconCannotUseAnEmptyGridOrNegativeStem(float grid, float stem)
        => Expect.FailedReason(IconSet.Validated(grid, stem), UIReason.Range);

    [Theory]
    [InlineData(-1f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    public void ACornerRefusesAnInvalidRadius(float radius)
        => Expect.FailedReason(Corners.Validated(0f, 0f, radius, 0f), UIReason.Range);

    // --- [SHADERS]

    public static TheoryData<string, HashMap<string, ColorValue>, UIReason> InvalidShaders => new() {
        { "half4 main(", [], UIReason.Refused },
        { "half4 main(float2 p) { return half4(1.0); }", HashMap<string, ColorValue>(("stray", new ColorValue.Fixed(Css.Red))), UIReason.Missing },
        { "uniform float missing; half4 main(float2 p) { return half4(missing); }", [], UIReason.Missing },
        { "uniform shader child; half4 main(float2 p) { return child.eval(p); }", [], UIReason.Missing },
    };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(InvalidShaders))]
    public void AShaderRefusesSyntaxErrorsAndIncompleteBindings(string shader, HashMap<string, ColorValue> bindings, UIReason reason)
        => Expect.FailedReason(Material.Drawn.Validated(shader, colors: bindings), reason);

    [Fact]
    public void AShaderLengthUniformUsesTheResolvedLocalPoints() {
        Material.Drawn band = Material.Drawn.Validated("""
            uniform float bandWidth;
            half4 main(float2 p) {
                return p.x < bandWidth ? half4(1, 0, 0, 1) : half4(0, 0, 1, 1);
            }
            """, lengths: HashMap(("bandWidth", StyleLength.Stroke))).ThrowIfFail();
        StyleRole role = new();
        ViewStyle style = ViewStyle.Unpainted with { Fills = Seq<Material>(band), Lengths = [(StyleLength.Stroke, new Metric.Points(11f))] };
        View banded = new View.Layers {
            Style = new(role) { Rules = new StyleSheet(HashMap((role, style))) },
        }.Grown();
        using SKImage image = Capture.Image(raster.Format).Run(raster.Composed(banded, SKRect.Create(40f, 24f)), 2f).Run();
        using SKPixmap pixels = image.PeekPixels();

        Assert.Equal(SKColors.Red, pixels.GetPixelColor(20, 24));
        Assert.Equal(SKColors.Blue, pixels.GetPixelColor(24, 24));
    }

    // --- [CONVOLUTION]

    public static TheoryData<SKSizeI, float[]> InvalidKernels => new() {
        { new SKSizeI(2, 3), [1f, 2f] },
        { new SKSizeI(0, 3), [] },
    };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(InvalidKernels))]
    public void AConvolutionRefusesAMissingOrIncompleteKernel(SKSizeI size, float[] weights)
        => Expect.FailedReason(Filter.Convolve.Validated(size, toSeq(weights), 1f, 0f), UIReason.Range);

    // --- [STROKES]

    [Theory]
    [InlineData(new[] { 4f })]
    [InlineData(new[] { 4f, 2f, 1f })]
    [InlineData(new[] { 0f, 0f })]
    [InlineData(new[] { 4f, -2f })]
    [InlineData(new[] { 4f, float.NaN })]
    public void ADashRefusesAnUnusableRhythm(float[] beats)
        => Expect.FailedReason(PathEffect.Dash.Validated(toSeq(beats)), UIReason.Range);

    // --- [FILTERS]

    public static TheoryData<FilterFunction, float> InvalidAmounts => new() {
        { FilterFunction.Blur, -1f },
        { FilterFunction.Grayscale, float.NaN },
        { FilterFunction.HueRotate, float.PositiveInfinity },
    };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(InvalidAmounts))]
    public void ACssFilterRefusesAnAmountOutsideItsDomain(FilterFunction filter, float amount)
        => Expect.FailedReason(Filter.Css.Validated(filter, amount), UIReason.Range);

    [Fact]
    public void BrightnessAfterInversionScalesTheComplementOfEachChannel()
        => Gen.Select(Gen.Byte, Gen.Byte, Gen.Byte, Gen.Int[1, 7]).Sample((red, green, blue, eighths) => {
            float gain = eighths / 8f;
            Seq<Filter> filters = [
                Filter.Css.Validated(FilterFunction.Invert, 1f).ThrowIfFail(),
                Filter.Css.Validated(FilterFunction.Brightness, gain).ThrowIfFail(),
            ];
            SKRect bounds = SKRect.Create(32f, 24f);
            using SKSurface flat = SKSurface.Create(raster.Format.WithSize(new SKSizeI(32, 24)));
            flat.Canvas.Clear(new SKColor(red, green, blue));
            using ImageSource.Still unfiltered = new(flat.Snapshot());
            StyleRole role = new();
            View view = new View.Image(unfiltered) {
                Style = new(role) { Rules = new StyleSheet(HashMap((role, ViewStyle.Unpainted with { Filters = filters }))) },
            }.Grown();
            using SKImage image = Capture.Image(raster.Format).Run(raster.Composed(view, bounds), 1f).Run();
            using SKPixmap pixels = image.PeekPixels();
            SKColor actual = pixels.GetPixelColor(16, 12);

            Vector3 complement = new Vector3(byte.MaxValue) - new Vector3(red, green, blue);
            Expect.Close(new Vector4(complement * gain, byte.MaxValue), new Vector4(actual.Red, actual.Green, actual.Blue, actual.Alpha),
                2d, static (expected, shown) => Vector4.Distance(expected, shown));
        }, iter: 32, threads: 1);

    [Fact]
    public void ASpotLightIlluminatesTheConeAndLeavesDistantPixelsDark() {
        SKRect bounds = SKRect.Create(32f, 32f);
        using SKSurface flat = SKSurface.Create(raster.Format.WithSize(new SKSizeI(32, 32)));
        flat.Canvas.Clear(SKColors.White);
        using ImageSource.Still source = new(flat.Snapshot());
        LightSource.Spot light = new(new SKPoint3(16f, 16f, 16f), new SKPoint3(16f, 16f, 0f), 1f, Angle.FromDegrees(12d));
        Filter.Lit filter = new(light, new Reflection.Diffuse(1f), new ColorValue.Fixed(Css.White), 1f);
        StyleRole role = new();
        View view = new View.Image(source) {
            Style = new(role) { Rules = new StyleSheet(HashMap((role, ViewStyle.Unpainted with { Filters = Seq<Filter>(filter) }))) },
        }.Grown();
        using SKImage image = Capture.Image(raster.Format).Run(raster.Composed(view, bounds), 1f).Run();
        using SKPixmap pixels = image.PeekPixels();

        Assert.InRange(pixels.GetPixelColor(16, 16).Red, (byte)240, byte.MaxValue);
        Assert.InRange(pixels.GetPixelColor(7, 16).Red, byte.MinValue, (byte)8);
    }

    // --- [DECODING]

    [Fact]
    public void ATruncatedImageHeaderIsRefusedAsUnreadable() {
        using SKData truncated = SKData.CreateCopy(new byte[] { 137, 80, 78, 71, 13, 10, 26, 10 });

        Expect.FailedReason(ImageSource.Encoded.Validated(truncated), UIReason.Unreadable);
    }
}
