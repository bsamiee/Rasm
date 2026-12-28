using System.Drawing;
using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FiltersAndConvolutionTests {

    // --- [CONVOLUTION]

    [Fact]
    public void SeparableConvolutionAppliesRowAndColumnWeightsToTheirOwnAxes() {
        PixelExtent extent = PixelExtent.Validated(9, 7).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X, p.Y, p.X * p.Y, 1f));
        Picture source = TextureSamples.Pass(pixels, extent);
        ImageFilter.Separable filter = new([0.25d, 0.25d, 0.5d], [0.5d, 0.5d, 0d], WrapMode.Clamp);

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(source, filter), extent).Run();

        Expect.Close(new Vector4(4.25f, 2.5f, 10.625f, 1f), result.View.Span[3, 4], 1e-5);
    }

    [Fact]
    public void ACorrelationWiderThanTheImageClampsBothEndsAndKeepsItsTapWeight() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X * p.X, p.Y, 0f, 1f));
        Picture source = TextureSamples.Pass(pixels, extent);
        const int Taps = 131;
        ImageFilter.Correlation filter = new(Taps, 1, [.. Enumerable.Repeat(1f / Taps, Taps)], WrapMode.Clamp);

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(source, filter), extent).Run();

        Assert.Equal((65f * 4f + 1f) / Taps, result.View.Span[1, 1].X, 1e-5f);
    }

    [Fact]
    public void ACorrelationEqualsAPointSpreadConvolutionWithItsTapsReversed() {
        PixelExtent extent = PixelExtent.Validated(8, 3).ThrowIfFail();
        PixelExtent spread = PixelExtent.Validated(5, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X + 1f, p.Y + 1f, 0f, 1f)), extent);
        ImageFilter.Correlation correlation = new(5, 1, [1f / 31f, 2f / 31f, 4f / 31f, 8f / 31f, 16f / 31f], WrapMode.Clamp);
        Picture reversed = TextureSamples.Pass([new(16f), new(8f), new(4f), new(2f), new(1f)], spread);

        PixelFrame correlated = TestHost.Renderer.Rendered(new Picture.Filtered(source, correlation), extent).Run();
        PixelFrame convolved = TestHost.Renderer.Rendered(new Picture.Convolved(source, reversed, WrapMode.Clamp), extent).Run();

        Expect.Close([.. convolved.View.Span], [.. correlated.View.Span], 1e-4f);
    }

    [Theory]
    [InlineData(false, 22f, 1176f)]
    [InlineData(true, 186f, 38024f)]
    public void IntegralHoldsInclusiveSumsAtTheSourceExtentWithoutABorder(bool squares, float interior, float total) {
        PixelExtent extent = PixelExtent.Validated(8, 6).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.Index + 1f, 0f, 0f, 1f));
        Picture source = TextureSamples.Pass(pixels, extent);

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(source, new ImageFilter.Integral(squares)), extent).Run();

        Assert.Equal(1f, result.View.Span[0, 0].X, 1e-5f);
        Assert.Equal(interior, result.View.Span[1, 1].X, 1e-5f);
        Assert.Equal(total, result.View.Span[extent.Height - 1, extent.Width - 1].X, 1e-5f);
    }

    public static TheoryData<int, int, Point[], Point[]> BoxFootprints { get; } = new() {
        { 3, 5, [new(4, 1), new(5, 3), new(3, 5)], [new(6, 3), new(4, 0), new(2, 1)] },
        { 2, 4, [new(4, 2), new(5, 5), new(5, 3)], [new(3, 3), new(6, 3), new(4, 1), new(4, 6)] },
    };

    [Theory]
    [MemberData(nameof(BoxFootprints), DisableDiscoveryEnumeration = true)]
    public void BoxAveragingSpreadsAnImpulseOverItsFootprintWithWidthAcrossAndHeightDown(int width, int height, Point[] inside, Point[] outside) {
        PixelExtent extent = PixelExtent.Validated(9, 7).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, p => p is { X: 4, Y: 3 } ? new Vector4(width * height, 0f, 0f, 1f) : Vector4.UnitW);
        Picture source = TextureSamples.Pass(pixels, extent);

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(source, new ImageFilter.Box(width, height)), extent).Run();

        Assert.All(inside, point => Assert.Equal(1f, result.View.Span[point.Y, point.X].X, 1e-5f));
        Assert.All(outside, point => Assert.Equal(0f, result.View.Span[point.Y, point.X].X, 1e-5f));
    }

    public static TheoryData<ImageFilter> IncompleteKernels { get; } = [
        new ImageFilter.Correlation(2, 3, [1f, 0f, 1f, 0f, 1f], WrapMode.Clamp),
        new ImageFilter.Dilate(2, 3, [0f, 0f, 0f, 0f, 0f]),
    ];

    [Theory]
    [MemberData(nameof(IncompleteKernels), DisableDiscoveryEnumeration = true)]
    public async Task AFilterRefusesAnIncompleteKernelWithItsCountReason(ImageFilter filter) {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Picture source = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One), extent);

        _ = await Expect.FailReasonAsync(TestHost.Renderer.Rendered(new Picture.Filtered(source, filter), extent), ImagingReason.Miscounted);
    }

    // --- [RESAMPLING]

    public static TheoryData<int, int, float[]> NearestScales { get; } = new() {
        { 5, 2, [1f, 3f] },
        { 3, 4, [0f, 1f, 1f, 2f] },
    };

    [Theory]
    [MemberData(nameof(NearestScales), DisableDiscoveryEnumeration = true)]
    public void NearestScalingPicksTheSourceTexelUnderEachOutputPixelCenter(int width, int scaledWidth, float[] expected) {
        PixelExtent extent = PixelExtent.Validated(width, 1).ThrowIfFail();
        PixelExtent scaled = PixelExtent.Validated(scaledWidth, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass(PixelSamples.Create(width, 1, static p => new Vector4(p.X, 0f, 0f, 1f)), extent);

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(source, new ImageFilter.Scale(scaled, Sampling.Nearest)), scaled).Run();

        Vector4[] texels = [.. result.View.Span];
        Expect.Close(expected, [.. texels.Select(static texel => texel.X)], 1e-5f);
    }

    public static TheoryData<Sampling> WideScaleKernels { get; } = [
        Sampling.Cubic, Sampling.Lanczos,
    ];

    [Theory]
    [MemberData(nameof(WideScaleKernels), DisableDiscoveryEnumeration = true)]
    public void AScalingKernelWithSidelobesUsesNeighborsBeyondTheBilinearFootprint(Sampling sampling) {
        PixelExtent extent = PixelExtent.Validated(8, 3).ThrowIfFail();
        PixelExtent enlarged = PixelExtent.Validated(16, 6).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => p.X < 4 ? Vector4.UnitW : Vector4.One);
        Picture source = TextureSamples.Pass(pixels, extent);

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(source, new ImageFilter.Scale(enlarged, sampling)), enlarged).Run();

        Assert.True(result.View.Span[2, 5].X < 0f);
        Assert.True(result.View.Span[2, 10].X > 1f);
        Assert.Equal(1f, result.View.Span[2, 5].X + result.View.Span[2, 10].X, 1e-5f);
    }

    // --- [LOCAL_FILTERS]

    private static Picture Brushed(Picture picture, PixelExtent extent, double radius, double uniformity, Kuwahara brush, Picture radii)
        => new Picture.Filtered(picture, new ImageFilter.Flattened(brush with {
            Radius = ShortSideLength.Of(radius, extent).ThrowIfFail(),
            Uniformity = ShortSideLength.Of(uniformity, extent).ThrowIfFail(),
        }) { Radii = Some(radii) });

    [Fact]
    public void AThingBeforeTheFocusStaysWholeBeforeABrightBackgroundOutOfFocus() {
        PixelExtent extent = PixelExtent.Validated(24, 12).ThrowIfFail();
        Vector4 near = new(0f, 0.25f, 0.5f, 1f);
        Vector4 far = new(8f, 0f, 0f, 1f);
        Vector4[] colors = PixelSamples.Create(extent.Width, extent.Height, p => p.X < 12 ? near : far);
        Vector4[] signedRadii = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X < 12 ? -1f : 6f, 0f, 0f, 1f));
        Iris iris = Iris.Round with { Blades = 8 };
        Picture source = TextureSamples.Pass(colors, extent);
        Picture radii = TextureSamples.Pass(signedRadii, extent);
        ImageFilter.Defocused lens = new(LensPupil.Round with { Iris = iris }, 6d) { Radii = Some(radii) };

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(source, lens), extent).Run();

        Expect.Close(near, result.View.Span[6, 9], 0.02);
    }

    [Fact]
    public void ALocalRadiusCanEraseOneImpulseAndLeaveItsTwinUntouched() {
        PixelExtent extent = PixelExtent.Validated(24, 9).ThrowIfFail();
        Vector4[] impulses = PixelSamples.Create(extent.Width, extent.Height, static p => p.Y is 4 && p.X is 5 or 18 ? Vector4.One : Vector4.UnitW);
        Picture map = TextureSamples.Pass([Vector4.UnitW, Vector4.One], PixelExtent.Validated(2, 1).ThrowIfFail());
        Picture filtered = Brushed(TextureSamples.Pass(impulses, extent), extent, 2d, 0d, Kuwahara.Classic, map);

        PixelFrame image = TestHost.Renderer.Rendered(filtered, extent).Run();

        Assert.Equal(Vector4.One, image.View.Span[4, 5]);
        Assert.InRange(image.View.Span[4, 18].X, 0f, 0.5f);
    }

    [Fact]
    public void AnisotropicSmoothingPreservesFlatTranslucentLightThroughEveryLocalRadius() {
        PixelExtent extent = PixelExtent.Validated(19, 17).ThrowIfFail();
        Picture ramp = Picture.Table([Vector4.UnitW, Vector4.One]).ThrowIfFail();
        Vector4 gray = new(0.125f, 0.25f, 0.375f, 0.5f);
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, _ => gray);
        Picture source = TextureSamples.Pass(pixels, extent);
        Picture brush = Brushed(source, extent, 4d, 1d, Kuwahara.Default with { Sharpness = 1f }, ramp);

        PixelFrame image = TestHost.Renderer.Rendered(brush, extent).Run();

        Expect.Close(pixels, [.. image.View.Span], 5e-4f);
    }

    [Fact]
    public void AnisotropicSmoothingLeavesAnUnselectedTranslucentImpulseAndSoftensItsSelectedTwin() {
        PixelExtent extent = PixelExtent.Validated(32, 15).ThrowIfFail();
        Vector4 pulse = new(0.25f, 0.125f, 0.375f, 0.5f);
        Vector4 clearColor = new(0f, 0f, 0f, 0.5f);
        Picture matte = Picture.Table([Vector4.UnitW, Vector4.UnitW, Vector4.One, Vector4.One]).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, p => p.Y is 7 && p.X is 8 or 23 ? pulse : clearColor);
        Picture input = TextureSamples.Pass(pixels, extent);
        Picture pass = Brushed(input, extent, 4d, 1d, Kuwahara.Default with { Sharpness = 1f }, matte);

        PixelFrame result = TestHost.Renderer.Rendered(pass, extent).Run();

        Expect.Close(pulse, result.View.Span[7, 8], 1e-5);
        Assert.InRange(result.View.Span[7, 23].X, 0f, 0.24f);
        Assert.Equal(pulse.W, result.View.Span[7, 23].W, 1e-5f);
    }

    // --- [EDGES]

    public static TheoryData<EdgeOperator, float, float> DarkTexelResponses { get; } = new() {
        { EdgeOperator.Sobel, 2f / 4f, float.Sqrt(2f) / 4f },
        { EdgeOperator.Scharr, 10f / 16f, 3f * float.Sqrt(2f) / 16f },
        { EdgeOperator.Prewitt, 1f / 3f, float.Sqrt(2f) / 3f },
        { EdgeOperator.RobertsCross, 1f, 1f },
        { EdgeOperator.Kirsch, 5f / 15f, 5f / 15f },
        { EdgeOperator.Robinson, 2f / 4f, 2f / 4f },
    };

    [Theory]
    [MemberData(nameof(DarkTexelResponses), DisableDiscoveryEnumeration = true)]
    public void AnEdgeOperatorWeighsADarkTexelByItsPublishedTapsAndGain(EdgeOperator edge, float beside, float diagonal) {
        PixelExtent extent = PixelExtent.Validated(32, 16).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => p is { X: 16, Y: 8 } ? Vector4.UnitW : Vector4.One);
        Picture input = TextureSamples.Pass(pixels, extent);

        PixelFrame response = TestHost.Renderer.Rendered(edge.Detected(input, EdgeChannel.Luma, Gamut.StandardRgb, 0d), extent).Run();

        Assert.Equal(0f, response.View.Span[3, 5].X, 1e-5f);
        Assert.Equal(beside, response.View.Span[8, 17].X, 1e-5f);
        Assert.Equal(diagonal, response.View.Span[9, 17].X, 1e-5f);
    }

    [Fact]
    public void ALocalStrokeWidensOnlyTheSelectedEdge() {
        PixelExtent extent = PixelExtent.Validated(32, 16).ThrowIfFail();
        Vector4 white = Vector4.One;
        Vector4 blue = new(0.25f, 0.5f, 0.125f, 1f);
        Picture matte = Picture.Table([Vector4.UnitW, Vector4.UnitW, Vector4.One, Vector4.One]).ThrowIfFail();
        ImageFilter.Lines lines = new(0.5f, new VaryingNumber(6f, Coverage: Some(matte)),
            new SignalLight(white, ColorTransform.Of([])), new SignalLight(blue, ColorTransform.Of([])), 1f);
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => p.X is 6 or 25 ? Vector4.One : Vector4.UnitW);
        Picture edges = TextureSamples.Pass(pixels, extent);

        PixelFrame image = TestHost.Renderer.Rendered(new Picture.Filtered(edges, lines), extent).Run();

        Assert.Equal(blue, image.View.Span[8, 6]);
        Assert.Equal(white, image.View.Span[8, 23]);
        Assert.Equal(blue, image.View.Span[8, 21]);
    }

    [Fact]
    public void ObjectContoursUseLocalWidthEvenWhenDepthDoesNotChangeAtTheBoundary() {
        PixelExtent extent = PixelExtent.Validated(48, 16).ThrowIfFail();
        Picture matte = Picture.Table([Vector4.UnitW, Vector4.UnitW, Vector4.One, Vector4.One]).ThrowIfFail();
        Picture ids = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X is >= 9 and < 39 ? 1f : 2f)), extent);
        Picture flat = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One), extent);
        ContourWidth width = new(new VaryingNumber(6f, Coverage: Some(matte)), None, None);
        ContourLine outline = new([(new ContourMarks.Identity(), ids)], 0f, width, new SignalLight(Vector4.UnitW, ColorTransform.Of([])));
        ImageFilter.Outlines draw = new(flat, [outline], new SignalLight(Vector4.One, ColorTransform.Of([])));

        PixelFrame image = TestHost.Renderer.Rendered(new Picture.Filtered(flat, draw), extent).Run();

        Assert.Equal(Vector4.One, image.View.Span[8, 9]);
        Assert.Equal(Vector4.One, image.View.Span[8, 24]);
        Assert.Equal(Vector4.UnitW, image.View.Span[8, 39]);
    }
}
