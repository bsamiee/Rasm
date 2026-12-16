using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[TestClass]
[OSCondition(OperatingSystems.OSX)]
public sealed class SortingAndReductionsTests {

    // --- [TENSOR_ORDER]

    [TestMethod]
    public void CompiledTensorOrderMapsAPermutationToDeclaredSlots() {
        using MPSGraph graph = MPSGraph.Create();
        using MPSGraphTensor first = graph.Placeholder([1], MPSDataType.Float32, name: null);
        using MPSGraphTensor second = graph.Placeholder([2], MPSDataType.Float32, name: null);
        using MPSGraphTensor third = graph.Placeholder([3], MPSDataType.Float32, name: null);

        Assert.AreSequenceEqual([2, 0, 1], GraphCache.Ordered([third, first, second], [first, second, third]).IfNone([]));
    }

    [TestMethod]
    public void CompiledTensorOrderRejectsRepeatedMissingAndUndeclaredHandles() {
        using MPSGraph graph = MPSGraph.Create();
        using MPSGraphTensor first = graph.Placeholder([1], MPSDataType.Float32, name: null);
        using MPSGraphTensor second = graph.Placeholder([2], MPSDataType.Float32, name: null);
        using MPSGraphTensor third = graph.Placeholder([3], MPSDataType.Float32, name: null);

        Assert.IsTrue(GraphCache.Ordered([first, first], [first, second]).IsNone);
        Assert.IsTrue(GraphCache.Ordered([first, second], [first, first]).IsNone);
        Assert.IsTrue(GraphCache.Ordered([first, third], [first, second]).IsNone);
        Assert.IsTrue(GraphCache.Ordered([first], [first, second]).IsNone);
        Assert.IsTrue(GraphCache.Ordered(compiled: null, [first, second]).IsNone);
    }

    // --- [SORTING]

    [TestMethod]
    public void ChannelSortPreservesStabilityAndOrdersNegativeZeroPositiveAndSpanSortOrdersSpans() {
        PixelExtent extent = PixelExtent.Validated(6, 1).ThrowIfFail();
        Vector4[] input = [
            new(2f, 10f, 0f, 1f),
            new(-0f, 20f, 0f, 1f),
            new(-3f, 30f, 0f, 1f),
            new(0f, 40f, 0f, 1f),
            new(2f, 50f, 0f, 1f),
            new(1f, 60f, 0f, 1f),
        ];

        PixelFrame ascending = PassEncoder.Rendered(new PixelPass.Sorted(PassEncoderTests.Data(input, extent).Opaque, SortOrder.Keyed.Validated(0, descending: false).ThrowIfFail()), extent).Run();
        Vector4[] asc = MemoryMarshal.Cast<float, Vector4>(ascending.Block).ToArray();
        Assert.AreEqual(-3f, asc[0].X);
        Assert.AreEqual(20f, asc[1].Y);
        Assert.AreEqual(40f, asc[2].Y);
        Assert.AreEqual(1f, asc[3].X);
        Assert.AreEqual(10f, asc[4].Y);
        Assert.AreEqual(50f, asc[5].Y);

        Vector4[] spanInput = [.. Seq(0.9f, 0.6f, 0.3f, 0.1f, 0.5f, 0.2f).Select(static level => new Vector4(level, level, level, 1f))];
        PixelPass spanPass = SortDirection.Right.Sorted(PassEncoderTests.Data(spanInput, extent).Opaque, SortMetric.Luma, GradingStyle.Linear, Gamut.StandardRgb, 0.15f, 0.75f);
        PixelFrame spanned = PassEncoder.Rendered(spanPass, extent).Run();
        Assert.AreSequenceEqual([spanInput[0], spanInput[2], spanInput[1], spanInput[3], spanInput[5], spanInput[4]], MemoryMarshal.Cast<float, Vector4>(spanned.Block).ToArray());
    }

    // --- [PREFIX_SUM_AND_SCORES]

    [TestMethod]
    public void PrefixSumAndNormalScoresMatchExactCpuOracles() {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        Vector4[] input = [
            new(1f, 2f, 3f, 1f), new(2f, 2f, 1f, 1f), new(3f, 1f, 2f, 1f), new(4f, 5f, 4f, 1f),
            new(5f, 1f, 1f, 1f), new(6f, 2f, 2f, 1f), new(7f, 3f, 3f, 1f), new(8f, 4f, 4f, 1f),
        ];
        PixelPass data = PassEncoderTests.Data(input, extent).Opaque;

        PixelFrame inclX = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: false)), extent).Run();
        Assert.AreEqual(10f, inclX.View.Span[0, 3].X, 1e-4f);
        Assert.AreEqual(26f, inclX.View.Span[1, 3].X, 1e-4f);

        PixelFrame exclX = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: true)), extent).Run();
        Assert.AreEqual(0f, exclX.View.Span[0, 0].X, 1e-4f);
        Assert.AreEqual(6f, exclX.View.Span[0, 3].X, 1e-4f);

        PixelFrame inclY = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.CumulativeSum(Axis: 0, Exclusive: false)), extent).Run();
        Assert.AreEqual(6f, inclY.View.Span[1, 0].X, 1e-4f);

        PixelFrame scores = PassEncoder.Rendered(new PixelPass.Filtered(data, new ImageFilter.NormalScores()), extent).Run();
        Vector4[] scorePixels = MemoryMarshal.Cast<float, Vector4>(scores.Block).ToArray();
        toSeq(scorePixels).Iter(static p => Assert.IsTrue(float.IsFinite(p.X)));
        Assert.AreEqual(0f, scorePixels.Sum(static p => p.X), 1e-3f);
        Assert.IsLessThan(scorePixels[^1].X, scorePixels[0].X);
        Assert.IsGreaterThan(0.5f, scorePixels[^1].X);
    }

    // --- [RANK_INDEX_AND_QUANTILES]

    [TestMethod]
    public void RankIndexWithNearestRankFalseClampsUnityRankWithinTotalBounds() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent strip = PixelExtent.Validated(5, 1).ThrowIfFail();
        using MPSGraph graph = MPSGraph.Create();
        MPSGraphTensor total = graph.Int(10);
        MPSGraphTensor ranks = graph.Values([0f, 0.25f, 0.5f, 0.999999f, 1f], MPSDataType.Float32);
        MPSGraphTensor nonNearest = graph.Shape(graph.As(graph.RankIndex(total, ranks, nearestRank: false), MPSDataType.Float32), [1, 1, 5, 1]);
        MPSGraphTensor nearest = graph.Shape(graph.As(graph.RankIndex(total, ranks, nearestRank: true), MPSDataType.Float32), [1, 1, 5, 1]);
        MPSGraphTensor zero = graph.Constant(0d, [1, 1, 5, 1], MPSDataType.Float32);
        MPSGraphTensor packed = graph.Join([nonNearest, nearest, zero, zero], 3);

        using MPSGraphDevice graphDevice = MPSGraphDevice.Create(device);
        using MPSGraphCompilationDescriptor descriptor = new() { WaitForCompilationCompletion = true };
        using NSDictionary<MPSGraphTensor, MPSGraphShapedType> emptyFeeds = new([], []);
        using MPSGraphExecutable exec = graph.Compile(graphDevice, emptyFeeds, [packed], targetOperations: null, descriptor);
        using IMTLCommandQueue? queue = device.CreateCommandQueue();
        Assert.IsNotNull(queue);
        using IMTLTexture outputTexture = PassEncoderTests.Texture(device, strip, new Vector4[5]);
        using MPSImage outputImage = new(outputTexture, 4);
        using NSArray<MPSImage> batch = NSArray<MPSImage>.FromNSObjects(outputImage);
        using MPSGraphTensorData outputData = new(batch);
        using IMTLCommandBuffer? raw = queue.CommandBuffer();
        Assert.IsNotNull(raw);
        using MPSCommandBuffer command = new(raw);
        MPSGraphTensorData[] results = exec.Encode(command, [], [outputData], executionDescriptor: null);
        try {
            command.Commit();
            command.WaitUntilCompleted();
            Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
        } finally {
            toSeq(results).Iter(static data => data.Dispose());
        }

        Vector4[] rows = PassEncoderTests.Read(outputTexture, strip);
        int[] nonNearestIndices = [.. rows.Select(static r => (int)r.X)];
        int[] nearestIndices = [.. rows.Select(static r => (int)r.Y)];
        Assert.AreSequenceEqual([0, 2, 5, 9, 9], nonNearestIndices);
        Assert.AreSequenceEqual([0, 2, 4, 9, 9], nearestIndices);
    }

    [TestMethod]
    public void PercentilesMatchExactSortedCpuOracleAcrossExtremeAndInteriorQuantiles() {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        float[] values = [.. Enumerable.Range(1, 256).Select(static i => i * 0.01f)];
        Vector4[] pixels = [.. values.Reverse().Select(static v => new Vector4(v, v, v, 1f))];
        PixelPass data = PassEncoderTests.Data(pixels, extent).Opaque;

        MeasuredValue.Levels extreme = Assert.IsInstanceOfType<MeasuredValue.Levels>(PassEncoder.Measure(data, new Measurement.Percentiles(0f, 1f, Some(Gamut.StandardRgb))).Run());
        Assert.AreEqual(0.01f, extreme.Low, 1e-4f);
        Assert.AreEqual(2.56f, extreme.High, 1e-4f);

        MeasuredValue.Levels interior = Assert.IsInstanceOfType<MeasuredValue.Levels>(PassEncoder.Measure(data, new Measurement.Percentiles(0.25f, 0.75f, Some(Gamut.StandardRgb))).Run());
        Assert.AreEqual(0.64f, interior.Low, 2e-2f);
        Assert.AreEqual(1.92f, interior.High, 2e-2f);
    }
}
