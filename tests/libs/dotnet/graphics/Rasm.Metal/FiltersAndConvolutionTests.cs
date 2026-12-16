using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[TestClass]
[OSCondition(OperatingSystems.OSX)]
public sealed class FiltersAndConvolutionTests {

    // --- [CONVOLUTION_AND_SEPARABILITY]

    [TestMethod]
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
        Assert.AreEqual(expectedMean, untiled.View.Span[10, 12].X, 1e-4f);
    }

    // --- [CLASSIC_FILTERS]

    [TestMethod]
    public void BoxIntegralTransposeDilateAndWarpScaleModesMatchOracles() {
        PixelExtent extent = PixelExtent.Validated(8, 6).ThrowIfFail();
        Vector4[] input = [.. Enumerable.Range(0, 48).Select(static i => new Vector4(i + 1, i % 8 + 0.5f, 2f, 1f))];
        PixelPass data = PassEncoderTests.Data(input, extent).Opaque;

        PixelFrame integral = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Integral(Squares: false)), PixelExtent.Validated(9, 7).ThrowIfFail()).Run();
        Assert.AreEqual(1f, integral.View.Span[0, 0].X, 1e-4f);
        Assert.AreEqual(1f + 2f + 9f + 10f, integral.View.Span[1, 1].X, 1e-3f);

        PixelFrame integralSq = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Integral(Squares: true)), PixelExtent.Validated(9, 7).ThrowIfFail()).Run();
        Assert.AreEqual(1f + 4f + 81f + 100f, integralSq.View.Span[1, 1].X, 1e-2f);

        PixelPass transposed = new PixelPass.Filtered(data, new ImageFilter.Transpose());
        PixelFrame turned = PassEncoder.Rendered(transposed, extent.Transposed).Run();
        Assert.AreSequenceEqual(input, from row in Enumerable.Range(0, extent.Height) from column in Enumerable.Range(0, extent.Width) select turned.View.Span[column, row]);

        PixelFrame oddBox = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Box(3, 3)), extent).Run();
        PixelFrame evenBox = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Box(2, 2)), extent).Run();
        Assert.AreEqual(29f, oddBox.View.Span[3, 4].X, 1e-4f);
        Assert.AreEqual(24.5f, evenBox.View.Span[3, 4].X, 1e-4f);

        PixelFrame dilated = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Dilate(3, 3, [0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f])), extent).Run();
        Assert.AreEqual(input[3 * 8 + 4].X, dilated.View.Span[2, 3].X, 1e-4f);

        PixelExtent scaledExtent = PixelExtent.Validated(16, 12).ThrowIfFail();
        foreach (Sampling sampling in Seq(Sampling.Nearest, Sampling.Cubic)) {
            PixelFrame scaled = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Scale(scaledExtent, sampling)), scaledExtent).Run();
            Assert.AreEqual(2f, scaled.View.Span[6, 8].Z, 1e-4f);
        }
    }

    [TestMethod]
    public void NativeScaleModesMatchDirectMetalPerformanceShadersResampling() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(8, 6).ThrowIfFail();
        PixelExtent enlarged = PixelExtent.Validated(16, 12).ThrowIfFail();
        Vector4[] input = PassEncoderTests.Samples(extent, 0.5f);
        Vector4[] opaque = [.. input.Select(static pixel => pixel with { W = 1f })];
        PixelPass data = PassEncoderTests.Data(opaque, extent).Opaque;
        using IMTLTexture source = PassEncoderTests.Texture(device, extent, opaque);
        using MPSImage sourceImage = new(source, 4);
        using IMTLCommandQueue? queue = device.CreateCommandQueue();
        Assert.IsNotNull(queue);
        Seq<(Sampling Sampling, Func<IMTLDevice, MPSImageScale> Create)>(
            (Sampling.Linear, static d => new MPSImageBilinearScale(d)),
            (Sampling.Lanczos, static d => new MPSImageLanczosScale(d))).Iter(scale => {
                using IMTLTexture output = PassEncoderTests.Texture(device, enlarged, new Vector4[enlarged.Width * enlarged.Height]);
                using MPSImage outputImage = new(output, 4);
                using MPSImageScale reference = scale.Create(device);
                reference.EdgeMode = MPSImageEdgeMode.Clamp;
                using IMTLCommandBuffer? command = queue.CommandBuffer();
                Assert.IsNotNull(command);
                reference.EncodeToCommandBuffer(command, sourceImage, outputImage);
                command.Commit();
                command.WaitUntilCompleted();
                Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);

                PixelFrame actual = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Scale(enlarged, scale.Sampling)), enlarged).Run();
                Assert.AreSequenceEqual(PassEncoderTests.Read(output, enlarged), MemoryMarshal.Cast<float, Vector4>(actual.Block).ToArray());
            });
    }

    // --- [OPTICS_EDGES_AND_CONTOURS]

    [TestMethod]
    public void BloomGhostsLocalToneKuwaharaAllEdgeOperatorsAndOneByOneLinesExecuteCleanly() {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        Vector4[] step = [.. Enumerable.Range(0, 256).Select(static i => i % 16 + i / 16 < 16 ? new Vector4(0.1f, 0.1f, 0.1f, 1f) : new Vector4(2f, 1.5f, 1f, 1f))];
        PixelPass data = PassEncoderTests.Data(step, extent).Opaque;

        foreach (ImageFilter filter in new ImageFilter[] {
            new ImageFilter.Bloom(3),
            new ImageFilter.Ghosts(1.5f, 2, 0.5f),
            new ImageFilter.LocalTone(0.2f, 0.2f, 0.1f, 4d, 8d, Gamut.StandardRgb),
            new ImageFilter.KuwaharaQuadrants(2d),
            new ImageFilter.KuwaharaSectors(2d, 1d, 4f, 0.5f),
        }) {
            PixelFrame rendered = PassEncoder.Rendered(new PixelPass.Filtered(data, filter), extent).Run();
            Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(rendered.View.Span[8, 8])));
        }

        foreach (EdgeOperator op in EdgeOperator.Items) {
            PixelFrame edges = PassEncoder.Rendered(op.Detected(data, new EdgeSource.Luma(Gamut.StandardRgb), 0d), extent).Run();
            Assert.IsGreaterThan(0f, edges.View.Span[8, 8].X + edges.View.Span[8, 7].X, $"Expected edge response at vertical boundary for {op.Key}");
        }

        PixelExtent one = PixelExtent.Validated(1, 1).ThrowIfFail();
        SignalLight black = new(new(0f, 0f, 0f, 1f), ColorTransform.Of([]));
        SignalLight white = new(Vector4.One, ColorTransform.Of([]));
        PixelFrame tinyLines = PassEncoder.Rendered(new PixelPass.Filtered(PassEncoderTests.Data([Vector4.One], one).Opaque, new ImageFilter.Lines(0.5f, 1f, black, white, 0f)), one).Run();
        Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(tinyLines.View.Span[0, 0])));
    }

    // --- [FIXTURES]

    private static void AssertFramesClose(PixelFrame expected, PixelFrame actual, float tolerance) {
        Assert.AreEqual(expected.Extent, actual.Extent);
        Assert.AreSequenceEqual(expected.Block, actual.Block, EqualityComparer<float>.Create((left, right) => left.Equals(right) || float.Abs(left - right) <= tolerance));
    }
}
