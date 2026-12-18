using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

public sealed class FiltersAndConvolutionTests {
    public static TheoryData<Sampling, float, float> ScaleSamples { get; } = new() {
        { Sampling.Nearest, 0f, 1f },
        { Sampling.Linear, 0.25f, 0.75f },
    };

    public static TheoryData<Sampling> WideScaleKernels { get; } = [
        Sampling.Cubic, Sampling.Lanczos,
    ];

    public static TheoryData<EdgeOperator> StepOperators { get; } = [
        EdgeOperator.Sobel, EdgeOperator.Scharr, EdgeOperator.Prewitt, EdgeOperator.RobertsCross, EdgeOperator.Kirsch, EdgeOperator.Robinson,
    ];

    public static TheoryData<ImageFilter> IncompleteKernels { get; } = [
        new ImageFilter.Convolution(2, 3, [1f, 0f, 1f, 0f, 1f], WrapMode.Clamp),
        new ImageFilter.Dilate(2, 3, [0f, 0f, 0f, 0f, 0f]),
    ];

    [Fact]
    public void SeparableConvolutionAppliesRowAndColumnWeightsToTheirOwnAxes() {
        PixelExtent extent = PixelExtent.Validated(9, 7).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X, p.Y, p.X * p.Y, 1f));
        PixelPass source = PassEncoderTests.Data(pixels, extent);
        ImageFilter.Separable filter = new([0.25d, 0.25d, 0.5d], [0.5d, 0.5d, 0d], WrapMode.Clamp);

        PixelFrame result = PassEncoder.Rendered(new PixelPass.Filtered(source, filter), extent).Run();

        Expect.Close(new Vector4(4.25f, 2.5f, 10.625f, 1f), result.View.Span[3, 4], 1e-5, static (expected, actual) => Vector4.Distance(expected, actual));
    }

    [Fact]
    public void AConvolutionWiderThanTheImageClampsBothEndsAndKeepsItsTapWeight() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X * p.X, p.Y, 0f, 1f));
        PixelPass source = PassEncoderTests.Data(pixels, extent);
        const int Taps = 131;
        ImageFilter.Convolution filter = new(Taps, 1, [.. Enumerable.Repeat(1f / Taps, Taps)], WrapMode.Clamp);

        PixelFrame result = PassEncoder.Rendered(new PixelPass.Filtered(source, filter), extent).Run();

        Assert.Equal((65f * 4f + 1f) / Taps, result.View.Span[1, 1].X, 1e-5f);
    }

    [Theory]
    [MemberData(nameof(IncompleteKernels), DisableDiscoveryEnumeration = true)]
    public async Task AFilterRefusesAnIncompleteKernelWithItsCountReason(ImageFilter filter) {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        PixelPass source = PassEncoderTests.Data(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One), extent);

        _ = await Expect.FailReasonAsync(PassEncoder.Rendered(new PixelPass.Filtered(source, filter), extent), ImagingReason.Miscounted);
    }

    [Theory]
    [InlineData(false, 22f)]
    [InlineData(true, 186f)]
    public void InteriorIntegralIncludesExactlyTheInclusiveRectangle(bool squares, float expected) {
        PixelExtent extent = PixelExtent.Validated(8, 6).ThrowIfFail();
        PixelExtent grown = PixelExtent.Validated(9, 7).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.Index + 1f, 0f, 0f, 1f));
        PixelPass source = PassEncoderTests.Data(pixels, extent);

        PixelFrame result = PassEncoder.Rendered(new PixelPass.Filtered(source, new ImageFilter.Integral(squares)), grown).Run();

        Assert.Equal(expected, result.View.Span[1, 1].X, 1e-5f);
    }

    [Theory]
    [InlineData(2, 24.5f)]
    [InlineData(3, 29f)]
    public void BoxAveragingUsesTheSpecifiedEvenOrOddFootprint(int size, float expected) {
        PixelExtent extent = PixelExtent.Validated(8, 6).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.Index + 1f, 0f, 0f, 1f));
        PixelPass source = PassEncoderTests.Data(pixels, extent);

        PixelFrame result = PassEncoder.Rendered(new PixelPass.Filtered(source, new ImageFilter.Box(size, size)), extent).Run();

        Assert.Equal(expected, result.View.Span[3, 4].X, 1e-5f);
    }

    [Theory]
    [MemberData(nameof(ScaleSamples), DisableDiscoveryEnumeration = true)]
    public void DoublingAStepSamplesPixelCentersWithoutMovingTheStep(Sampling sampling, float left, float right) {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        PixelExtent enlarged = PixelExtent.Validated(4, 4).ThrowIfFail();
        Vector4[] pixels = [Vector4.UnitW, Vector4.One, Vector4.UnitW, Vector4.One];
        PixelPass source = PassEncoderTests.Data(pixels, extent);

        PixelFrame result = PassEncoder.Rendered(new PixelPass.Filtered(source, new ImageFilter.Scale(enlarged, sampling)), enlarged).Run();

        float[] expected = [0f, left, right, 1f];
        float[] actual = [.. Enumerable.Range(0, enlarged.Width).Select(x => result.View.Span[1, x].X)];
        Expect.Close(expected, actual, 1e-4f);
    }

    [Theory]
    [MemberData(nameof(WideScaleKernels), DisableDiscoveryEnumeration = true)]
    public void AScalingKernelWithSidelobesUsesNeighborsBeyondTheBilinearFootprint(Sampling sampling) {
        PixelExtent extent = PixelExtent.Validated(8, 3).ThrowIfFail();
        PixelExtent enlarged = PixelExtent.Validated(16, 6).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => p.X < 4 ? Vector4.UnitW : Vector4.One);
        PixelPass source = PassEncoderTests.Data(pixels, extent);

        PixelFrame result = PassEncoder.Rendered(new PixelPass.Filtered(source, new ImageFilter.Scale(enlarged, sampling)), enlarged).Run();

        Assert.True(result.View.Span[2, 5].X < 0f);
        Assert.True(result.View.Span[2, 10].X > 1f);
        Assert.Equal(1f, result.View.Span[2, 5].X + result.View.Span[2, 10].X, 1e-5f);
    }

    [Fact]
    public void DepthGatherDoesNotBleedAHighEnergyBackgroundOntoTheNearSurface() {
        PixelExtent extent = PixelExtent.Validated(24, 12).ThrowIfFail();
        Vector4 near = new(0f, 0.25f, 0.5f, 1f);
        Vector4 far = new(8f, 0f, 0f, 1f);
        Vector4[] colors = PixelSamples.Create(extent.Width, extent.Height, p => p.X < 12 ? near : far);
        Vector4[] signedRadii = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X < 12 ? -1f : 6f, 0f, 0f, 1f));
        Iris iris = Iris.Create(8, 0d, 1d, 0d, 1d);
        PixelPass source = PassEncoderTests.Data(colors, extent);
        PixelPass radii = PassEncoderTests.Data(signedRadii, extent);
        ImageFilter.BokehGather gather = new(iris, 0d, radii, Smoothing: 0d, Cap: 6d);

        PixelFrame result = PassEncoder.Rendered(new PixelPass.Filtered(source, gather), extent).Run();

        Expect.Close(near, result.View.Span[6, 11], 1e-5, static (expected, actual) => Vector4.Distance(expected, actual));
    }

    [Fact]
    public void ALocalRadiusCanEraseOneImpulseAndLeaveItsTwinUntouched() {
        PixelExtent extent = PixelExtent.Validated(24, 9).ThrowIfFail();
        Vector4[] impulses = PixelSamples.Create(extent.Width, extent.Height, static p => p.Y is 4 && p.X is 5 or 18 ? Vector4.One : Vector4.UnitW);
        PixelPass map = PassEncoderTests.Data([Vector4.UnitW, Vector4.One], PixelExtent.Validated(2, 1).ThrowIfFail());
        PixelPass filtered = Kuwahara.Quadrants(PassEncoderTests.Data(impulses, extent), new VaryingNumber(2f, Coverage: Some(map)));

        PixelFrame image = PassEncoder.Rendered(filtered, extent).Run();

        Assert.Equal(Vector4.One, image.View.Span[4, 5]);
        Assert.Equal(1f / 9f, image.View.Span[4, 18].X, 1e-5f);
    }

    [Theory]
    [MemberData(nameof(StepOperators), DisableDiscoveryEnumeration = true)]
    public void AnEdgeOperatorRespondsAtTheStepAndRejectsBothConstantRegions(EdgeOperator edge) {
        PixelExtent extent = PixelExtent.Validated(32, 16).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => p.X < 16 ? Vector4.UnitW : Vector4.One);
        PixelPass input = PassEncoderTests.Data(pixels, extent);

        PixelFrame response = PassEncoder.Rendered(edge.Detected(input, new EdgeSource.Luma(Gamut.StandardRgb), 0d), extent).Run();

        Assert.Equal(0f, response.View.Span[8, 5].X, 1e-5f);
        Assert.Equal(0f, response.View.Span[8, 26].X, 1e-5f);
        Assert.True(response.View.Span[8, 15].X + response.View.Span[8, 16].X > 0f);
    }

    [Fact]
    public void ALocalStrokeWidensOnlyTheSelectedEdge() {
        PixelExtent extent = PixelExtent.Validated(32, 16).ThrowIfFail();
        Vector4 white = Vector4.One;
        Vector4 blue = new(0.25f, 0.5f, 0.125f, 1f);
        PixelPass matte = PixelPass.Table([Vector4.UnitW, Vector4.UnitW, Vector4.One, Vector4.One]).ThrowIfFail();
        ImageFilter.Lines lines = new(0.5f, new VaryingNumber(6f, Coverage: Some(matte)),
            new SignalLight(white, ColorTransform.Of([])), new SignalLight(blue, ColorTransform.Of([])), 1f);
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => p.X is 6 or 25 ? Vector4.One : Vector4.UnitW);
        PixelPass edges = PassEncoderTests.Data(pixels, extent);

        PixelFrame image = PassEncoder.Rendered(new PixelPass.Filtered(edges, lines), extent).Run();

        Assert.Equal(blue, image.View.Span[8, 6]);
        Assert.Equal(white, image.View.Span[8, 23]);
        Assert.Equal(blue, image.View.Span[8, 21]);
    }

    [Fact]
    public void ObjectContoursUseLocalWidthEvenWhenDepthDoesNotChangeAtTheBoundary() {
        PixelExtent extent = PixelExtent.Validated(48, 16).ThrowIfFail();
        PixelPass matte = PixelPass.Table([Vector4.UnitW, Vector4.UnitW, Vector4.One, Vector4.One]).ThrowIfFail();
        PixelPass ids = PassEncoderTests.Data(PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X is >= 9 and < 39 ? 1f : 2f)), extent);
        PixelPass flat = PassEncoderTests.Data(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One), extent);
        ContourWidth width = new(new VaryingNumber(6f, Coverage: Some(matte)), None, None);
        ContourLine outline = new([(new ContourMarks.Identity(), ids)], 0f, width, new SignalLight(Vector4.UnitW, ColorTransform.Of([])));
        ImageFilter.Outlines draw = new(flat, [outline], new SignalLight(Vector4.One, ColorTransform.Of([])));

        PixelFrame image = PassEncoder.Rendered(new PixelPass.Filtered(flat, draw), extent).Run();

        Assert.Equal(Vector4.One, image.View.Span[8, 9]);
        Assert.Equal(Vector4.One, image.View.Span[8, 24]);
        Assert.Equal(Vector4.UnitW, image.View.Span[8, 39]);
    }

    [Fact]
    public void AnisotropicSmoothingPreservesFlatTranslucentLightThroughEveryLocalRadius() {
        PixelExtent extent = PixelExtent.Validated(19, 17).ThrowIfFail();
        PixelPass ramp = PixelPass.Table([Vector4.UnitW, Vector4.One]).ThrowIfFail();
        Vector4 gray = new(0.125f, 0.25f, 0.375f, 0.5f);
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, _ => gray);
        PixelPass source = PassEncoderTests.Data(pixels, extent);
        PixelPass brush = Kuwahara.Sectors(source, new VaryingNumber(4f, Coverage: Some(ramp)), 1d, 1f, 1f, 0f).ThrowIfFail();

        PixelFrame image = PassEncoder.Rendered(brush, extent).Run();

        Expect.Close(pixels, MemoryMarshal.Cast<float, Vector4>(image.Block), 5e-4f);
    }

    [Fact]
    public void AnisotropicSmoothingLeavesAnUnselectedTranslucentImpulseAndSoftensItsSelectedTwin() {
        PixelExtent extent = PixelExtent.Validated(32, 15).ThrowIfFail();
        Vector4 pulse = new(0.25f, 0.125f, 0.375f, 0.5f);
        Vector4 clearColor = new(0f, 0f, 0f, 0.5f);
        PixelPass matte = PixelPass.Table([Vector4.UnitW, Vector4.UnitW, Vector4.One, Vector4.One]).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, p => p.Y is 7 && p.X is 8 or 23 ? pulse : clearColor);
        PixelPass input = PassEncoderTests.Data(pixels, extent);
        PixelPass pass = Kuwahara.Sectors(input, new VaryingNumber(4f, Coverage: Some(matte)), 1d, 1f, 1f, 0f).ThrowIfFail();

        PixelFrame result = PassEncoder.Rendered(pass, extent).Run();

        Expect.Close(pulse, result.View.Span[7, 8], 1e-5, static (expected, actual) => Vector4.Distance(expected, actual));
        Assert.InRange(result.View.Span[7, 23].X, 0f, 0.24f);
        Assert.Equal(pulse.W, result.View.Span[7, 23].W, 1e-5f);
    }
}
