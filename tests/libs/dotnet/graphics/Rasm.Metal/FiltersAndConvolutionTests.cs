using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FiltersAndConvolutionTests {

    // --- [CONVOLUTION_AND_SEPARABILITY]

    [Fact]
    public void SeparableAndWideConvolutionMatchIndependentOracles() {
        PixelExtent extent = PixelExtent.Validated(24, 20).ThrowIfFail();
        Vector4[] input = [.. Enumerable.Range(0, extent.Width * extent.Height).Select(static i => new Vector4(i % 7 * 0.2f, i * 3 % 5 * 0.25f, 0.5f, 1f))];
        PixelPass data = PassEncoderTests.Data(input, extent).Opaque;

        double[] row = [0.2d, 0.5d, 0.3d];
        double[] col = [0.25d, 0.5d, 0.25d];
        float[] outer = [.. col.SelectMany(c => row.Select(r => (float)(c * r)))];

        PixelFrame sepOut = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Separable([.. row], [.. col], WrapMode.Clamp)), extent).Run();
        PixelFrame fullOut = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Convolution(3, 3, [.. outer], WrapMode.Clamp)), extent).Run();
        AssertFramesClose(sepOut, fullOut, 1e-4f);

        const int WideSide = 131;
        float[] wideWeights = [.. Enumerable.Repeat(1f / WideSide, WideSide)];
        PixelFrame untiled = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Convolution(WideSide, 1, [.. wideWeights], WrapMode.Clamp)), extent).Run();
        float expectedMean = Enumerable.Range(-(WideSide / 2), WideSide)
            .Average(dx => input[10 * extent.Width + int.Clamp(12 + dx, 0, extent.Width - 1)].X);
        Assert.Equal(expectedMean, untiled.View.Span[10, 12].X, 1e-4f);
    }

    // --- [CLASSIC_FILTERS]

    [Fact]
    public void BoxIntegralTransposeDilateAndWarpScaleModesMatchOracles() {
        PixelExtent extent = PixelExtent.Validated(8, 6).ThrowIfFail();
        Vector4[] input = [.. Enumerable.Range(0, 48).Select(static i => new Vector4(i + 1, i % 8 + 0.5f, 2f, 1f))];
        PixelPass data = PassEncoderTests.Data(input, extent).Opaque;

        PixelFrame integral = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Integral(Squares: false)), PixelExtent.Validated(9, 7).ThrowIfFail()).Run();
        Assert.Equal(1f, integral.View.Span[0, 0].X, 1e-4f);
        Assert.Equal(1f + 2f + 9f + 10f, integral.View.Span[1, 1].X, 1e-3f);

        PixelFrame integralSq = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Integral(Squares: true)), PixelExtent.Validated(9, 7).ThrowIfFail()).Run();
        Assert.Equal(1f + 4f + 81f + 100f, integralSq.View.Span[1, 1].X, 1e-2f);

        PixelPass transposed = new PixelPass.Filtered(data, new ImageFilter.Transpose());
        PixelFrame turned = PassEncoder.Rendered(transposed, extent.Transposed).Run();
        Assert.Equal(input, from row in Enumerable.Range(0, extent.Height) from column in Enumerable.Range(0, extent.Width) select turned.View.Span[column, row]);

        PixelFrame oddBox = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Box(3, 3)), extent).Run();
        PixelFrame evenBox = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Box(2, 2)), extent).Run();
        Assert.Equal(29f, oddBox.View.Span[3, 4].X, 1e-4f);
        Assert.Equal(24.5f, evenBox.View.Span[3, 4].X, 1e-4f);

        PixelFrame dilated = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Dilate(3, 3, [0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f])), extent).Run();
        Assert.Equal(input[3 * 8 + 4].X, dilated.View.Span[2, 3].X, 1e-4f);

        PixelExtent scaledExtent = PixelExtent.Validated(16, 12).ThrowIfFail();
        foreach (Sampling sampling in Seq(Sampling.Nearest, Sampling.Cubic)) {
            PixelFrame scaled = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Scale(scaledExtent, sampling)), scaledExtent).Run();
            Assert.Equal(2f, scaled.View.Span[6, 8].Z, 1e-4f);
        }
    }

    [Fact]
    public void NativeScaleModesMatchDirectMetalPerformanceShadersResampling() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.NotNull(device);
        PixelExtent extent = PixelExtent.Validated(8, 6).ThrowIfFail();
        PixelExtent enlarged = PixelExtent.Validated(16, 12).ThrowIfFail();
        Vector4[] input = PassEncoderTests.Samples(extent, 0.5f);
        Vector4[] opaque = [.. input.Select(static pixel => pixel with { W = 1f })];
        PixelPass data = PassEncoderTests.Data(opaque, extent).Opaque;
        using IMTLTexture source = PassEncoderTests.Texture(device, extent, opaque);
        using MPSImage sourceImage = new(source, 4);
        using IMTLCommandQueue? queue = device.CreateCommandQueue();
        Assert.NotNull(queue);
        Seq<(Sampling Sampling, Func<IMTLDevice, MPSImageScale> Create)>(
            (Sampling.Linear, static d => new MPSImageBilinearScale(d)),
            (Sampling.Lanczos, static d => new MPSImageLanczosScale(d))).Iter(scale => {
                using IMTLTexture output = PassEncoderTests.Texture(device, enlarged, new Vector4[enlarged.Width * enlarged.Height]);
                using MPSImage outputImage = new(output, 4);
                using MPSImageScale reference = scale.Create(device);
                reference.EdgeMode = MPSImageEdgeMode.Clamp;
                using IMTLCommandBuffer? command = queue.CommandBuffer();
                Assert.NotNull(command);
                reference.EncodeToCommandBuffer(command, sourceImage, outputImage);
                command.Commit();
                command.WaitUntilCompleted();
                Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);

                PixelFrame actual = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Scale(enlarged, scale.Sampling)), enlarged).Run();
                Assert.Equal(PassEncoderTests.Read(output, enlarged), MemoryMarshal.Cast<float, Vector4>(actual.Block).ToArray());
            });
    }

    [Fact]
    public void ALocalRadiusCanEraseOneImpulseAndLeaveItsTwinUntouched() {
        PixelExtent extent = PixelExtent.Validated(24, 9).ThrowIfFail();
        Vector4[] impulses = [.. Enumerable.Range(0, 216).Select(static i => i is 101 or 114 ? Vector4.One : Vector4.UnitW)];
        PixelPass map = PassEncoderTests.Data([Vector4.UnitW, Vector4.One], PixelExtent.Validated(2, 1).ThrowIfFail());
        PixelPass filtered = Kuwahara.Quadrants(PassEncoderTests.Data(impulses, extent), new VaryingNumber(2f, Coverage: Some(map)));
        PixelFrame image = PassEncoder.Rendered(filtered, extent).Run();

        Assert.Equal(Vector4.One, image.View.Span[4, 5]);
        Assert.Equal(1f / 9f, image.View.Span[4, 18].X, 1e-5f);
    }

    [Fact]
    public void AnEdgeDetectorRejectsConstantLightOnBothSidesOfAStep() {
        PixelExtent extent = PixelExtent.Validated(32, 16).ThrowIfFail();
        PixelPass input = PassEncoderTests.Data([.. Enumerable.Range(0, 512).Select(static i => i % 32 < 16 ? Vector4.UnitW : Vector4.One)], extent);

        Assert.All(EdgeOperator.Items, op => {
            PixelFrame response = PassEncoder.Rendered(op.Detected(input, new EdgeSource.Luma(Gamut.StandardRgb), 0d), extent).Run();
            Assert.Equal(0f, response.View.Span[8, 5].X, 1e-5f);
            Assert.Equal(0f, response.View.Span[8, 26].X, 1e-5f);
            Assert.True(response.View.Span[8, 15].X + response.View.Span[8, 16].X > 0f, op.Key);
        });
    }

    [Fact]
    public void ALineWithNoEdgeLeavesOnlyItsUnderpaint() {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        SignalLight ink = new(Vector4.One, ColorTransform.Of([]));
        SignalLight paper = new(new Vector4(0.25f, 0.5f, 0.125f, 1f), ColorTransform.Of([]));
        ImageFilter.Lines lines = new(0.5f, new VaryingNumber(1f), ink, paper, 0f);
        PixelPass empty = PassEncoderTests.Data([Vector4.UnitW], extent);

        Assert.Equal(paper.Linear, PassEncoder.Rendered(new PixelPass.Filtered(empty, lines), extent).Run().View.Span[0, 0]);
    }


    private static void AssertFramesClose(PixelFrame expected, PixelFrame actual, float tolerance) {
        Assert.Equal(expected.Extent, actual.Extent);
        Assert.Equal(expected.Block.ToArray(), actual.Block.ToArray(), EqualityComparer<float>.Create((left, right) => left.Equals(right) || float.Abs(left - right) <= tolerance));
    }
}
