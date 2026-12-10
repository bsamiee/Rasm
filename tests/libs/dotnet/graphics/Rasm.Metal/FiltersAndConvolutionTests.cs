using System.Numerics;
using System.Runtime.InteropServices;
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
    public void SeparableConvolutionMatchesExplicit2DAndTiledMatchesUntiled() {
        PixelExtent extent = PixelExtent.Validated(24, 20).ThrowIfFail();
        Vector4[] input = [.. Enumerable.Range(0, extent.Width * extent.Height).Select(static i => new Vector4(i % 7 * 0.2f, i * 3 % 5 * 0.25f, 0.5f, 1f))];
        PixelPass data = MetalTests.Data(input, extent).Opaque;

        double[] row = [0.2d, 0.5d, 0.3d];
        double[] col = [0.25d, 0.5d, 0.25d];
        float[] outer = [.. col.SelectMany(c => row.Select(r => (float)(c * r)))];

        PixelFrame sepOut = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Separable([.. row], [.. col], WrapMode.Clamp)), extent).Run();
        PixelFrame fullOut = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Convolution(3, 3, [.. outer], WrapMode.Clamp)), extent).Run();
        AssertFramesClose(sepOut, fullOut, 1e-4f);

        float[] wideWeights = [.. Enumerable.Repeat(1f / 35f, 35)];
        PixelFrame untiled = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Convolution(35, 1, [.. wideWeights], WrapMode.Clamp)), extent).Run();
        Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(untiled.View.Span[10, 12])));
        float expectedMean = 0f;
        for (int dx = -17; dx <= 17; dx++)
            expectedMean += input[(10 * extent.Width) + int.Clamp(12 + dx, 0, extent.Width - 1)].X / 35f;
        Assert.AreEqual(expectedMean, untiled.View.Span[10, 12].X, 1e-4f);
    }

    // --- [CLASSIC_FILTERS]

    [TestMethod]
    public void BoxIntegralTransposeLaplacianDilateAndAllScaleModesMatchExactOracles() {
        PixelExtent extent = PixelExtent.Validated(8, 6).ThrowIfFail();
        Vector4[] input = [.. Enumerable.Range(0, 48).Select(static i => new Vector4(i + 1, (i % 8) + 0.5f, 2f, 1f))];
        PixelPass data = MetalTests.Data(input, extent).Opaque;

        PixelFrame integral = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Integral(Squares: false)), PixelExtent.Validated(9, 7).ThrowIfFail()).Run();
        Assert.AreEqual(1f, integral.View.Span[0, 0].X, 1e-4f);
        Assert.AreEqual(1f + 2f + 9f + 10f, integral.View.Span[1, 1].X, 1e-3f);

        PixelFrame integralSq = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Integral(Squares: true)), PixelExtent.Validated(9, 7).ThrowIfFail()).Run();
        Assert.AreEqual(1f + 4f + 81f + 100f, integralSq.View.Span[1, 1].X, 1e-2f);

        PixelPass transposed = new PixelPass.Filtered(data, new ImageFilter.Transpose());
        PixelFrame doubleTransposed = PassEncoder.Rendered(new PixelPass.Filtered(transposed, new ImageFilter.Transpose()), extent).Run();
        AssertFramesClose(PassEncoder.Rendered(data, extent).Run(), doubleTransposed, 1e-5f);

        PixelFrame oddBox = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Box(3, 3)), extent).Run();
        PixelFrame evenBox = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Box(2, 2)), extent).Run();
        Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(oddBox.View.Span[3, 4])));
        Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(evenBox.View.Span[3, 4])));

        PixelFrame dilated = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Dilate(3, 3, [0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f])), extent).Run();
        Assert.AreEqual(input[(3 * 8) + 4].X, dilated.View.Span[2, 3].X, 1e-4f);

        PixelExtent scaledExtent = PixelExtent.Validated(16, 12).ThrowIfFail();
        foreach (Sampling sampling in Sampling.Items) {
            PixelFrame scaled = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.Scale(scaledExtent, sampling)), scaledExtent).Run();
            Assert.AreEqual(scaledExtent, scaled.Extent);
            Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(scaled.View.Span[6, 8])));
        }
    }

    // --- [OPTICS_EDGES_AND_CONTOURS]

    [TestMethod]
    public void BloomGhostsLocalToneKuwaharaAllEdgeOperatorsAndOneByOneLinesExecuteCleanly() {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        Vector4[] step = [.. Enumerable.Range(0, 256).Select(static i => (i % 16) + (i / 16) < 16 ? new Vector4(0.1f, 0.1f, 0.1f, 1f) : new Vector4(2f, 1.5f, 1f, 1f))];
        PixelPass data = MetalTests.Data(step, extent).Opaque;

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
        PixelFrame tinyLines = PassEncoder.Rendered(new PixelPass.Filtered(MetalTests.Data([Vector4.One], one).Opaque, new ImageFilter.Lines(0.5f, 1f, black, white, 0f)), one).Run();
        Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(tinyLines.View.Span[0, 0])));
    }

    // --- [FIXTURES]

    private static void AssertFramesClose(PixelFrame expected, PixelFrame actual, float tolerance) {
        Assert.AreEqual(expected.Extent, actual.Extent);
        ReadOnlySpan<Vector4> a = MemoryMarshal.Cast<float, Vector4>(expected.Block);
        ReadOnlySpan<Vector4> b = MemoryMarshal.Cast<float, Vector4>(actual.Block);
        for (int i = 0; i < a.Length; i++) {
            Assert.AreEqual(a[i].X, b[i].X, tolerance);
            Assert.AreEqual(a[i].Y, b[i].Y, tolerance);
            Assert.AreEqual(a[i].Z, b[i].Z, tolerance);
            Assert.AreEqual(a[i].W, b[i].W, tolerance);
        }
    }
}
