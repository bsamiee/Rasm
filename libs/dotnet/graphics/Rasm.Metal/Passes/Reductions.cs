using System.Drawing;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record CellCounts(PixelExtent Extent, PixelExtent Plot, int Planes) : GraphPass([new(Extent)], [new(Plot)]) {
    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        (int count, int cells) = (Extent.Width * Extent.Height, Plot.Width * Plot.Height);
        MPSGraphTensor cell = graph.Binned(graph.Transpose(graph.Reshape(graph.Slice(feeds[0], 3, 0, Planes, name: null), [count, Planes], name: null), 0, 1, name: null), cells);
        MPSGraphTensor tallied = graph.ScatterAlongAxis(1, graph.Constant(1d, [Planes, count], MPSDataType.Int32), cell, [Planes, cells], MPSGraphScatterMode.Add, name: null);
        MPSGraphTensor padded = graph.Pad(graph.Cast(tallied, MPSDataType.Float32, name: null), MPSGraphPaddingMode.Constant, [0, 0], [4 - Planes, 0], 0d, name: null);
        return [graph.Reshape(graph.Transpose(padded, 0, 1, name: null), Targets[0].Shape, name: null)];
    }
}

internal sealed record ClusterMoments(PixelExtent Extent, int Count)
    : GraphPass([new(Extent), new(Extent)], [new(PixelExtent.Validated(Count, 2).ThrowIfFail())]) {
    private const int Fields = 6;

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor row = graph.Cast(graph.Reshape(graph.CoordinateAlongAxis(0, [Extent.Height, Extent.Width], name: null), [count], name: null), MPSDataType.Int32, name: null);
        MPSGraphTensor bucket = graph.Binned(graph.Plane(feeds[1], 0, count), Count) + row * graph.Int(Count + 1);
        MPSGraphTensor members = graph.Reshape(graph.ConcatTensors([graph.Colors(feeds[0]), graph.Slice(feeds[1], 3, 1, 2, name: null), graph.Channel(feeds[1], 3)], 3, name: null), [count, Fields], name: null);
        MPSGraphTensor rows = graph.Reshape(
            graph.Scatter(members, bucket, [Extent.Height * (Count + 1), Fields], 0, MPSGraphScatterMode.Add, name: null), [Extent.Height, Count + 1, Fields], name: null);
        MPSGraphTensor sums = graph.Slice(graph.Reshape(graph.ReductionSum(rows, 0, name: null), [Count + 1, Fields], name: null), 0, 0, Count, name: null);
        MPSGraphTensor held = graph.Slice(sums, 1, Fields - 1, 1, name: null);
        MPSGraphTensor means = graph.DivisionNoNaN(graph.Slice(sums, 1, 0, Fields - 1, name: null), held, name: null);
        MPSGraphTensor shares = graph.DivisionNoNaN(held, graph.ReductionSum(held, 0, name: null), name: null);
        MPSGraphTensor colors = graph.ConcatTensors([graph.Slice(means, 1, 0, 3, name: null), shares], 1, name: null);
        MPSGraphTensor places = graph.ConcatTensors([graph.Slice(means, 1, 3, 2, name: null), graph.Constant(0d, [Count, 2], MPSDataType.Float32)], 1, name: null);
        return [graph.Reshape(graph.ConcatTensors([colors, places], 0, name: null), Targets[0].Shape, name: null)];
    }
}

internal sealed record ReachHotspot(PixelExtent Extent, Rectangle Interior)
    : GraphPass([new(Extent), new(Statistics.Texel), new(Statistics.Texel)], [new(Statistics.Bounds)]) {
    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        MPSGraphTensor crop = graph.Slice(graph.Slice(feeds[0], 1, Interior.Top, Interior.Height, name: null), 2, Interior.Left, Interior.Width, name: null);
        MPSGraphTensor values = graph.Reshape(graph.DivisionNoNaN(graph.Channel(crop, 0), graph.Channel(crop, 3), name: null), [Interior.Width * Interior.Height], name: null);
        MPSGraphTensor index = graph.Reshape(graph.ReductionArgMaximum(values, 0, name: null), [1], name: null);
        MPSGraphTensor width = graph.Int(Interior.Width);
        MPSGraphTensor column = graph.Modulo(index, width, name: null);
        MPSGraphTensor row = (index - column) / width;
        MPSGraphTensor totals = graph.Reshape(feeds[1], [4], name: null);
        MPSGraphTensor count = graph.Slice(totals, 0, 3, 1, name: null);
        MPSGraphTensor mean = graph.DivisionNoNaN(graph.Slice(totals, 0, 1, 1, name: null), count * graph.Scalar(3d), name: null);
        MPSGraphTensor quantile = graph.Plane(feeds[2], 0, 1);
        MPSGraphTensor place = graph.ConcatTensors([column, row], 0, name: null);
        MPSGraphTensor center = graph.Cast(place, MPSDataType.Float32, name: null) + graph.Values([Interior.Left + 0.5f, Interior.Top + 0.5f], MPSDataType.Float32);
        MPSGraphTensor unit = center / graph.Values<float>([Extent.Width, Extent.Height], MPSDataType.Float32);
        return [graph.Reshape(graph.ConcatTensors([unit, graph.Pick(values, index), count, quantile, mean, graph.Constant(0d, [2], MPSDataType.Float32)], 0, name: null), Targets[0].Shape, name: null)];
    }
}

internal sealed record FrameDifference(PixelExtent Extent)
    : GraphPass([new(Extent), new(Extent)], [new(PixelExtent.Validated(Extent.Width, Extent.Height + 1).ThrowIfFail())]) {
    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        MPSGraphTensor zero = graph.Scalar(0d);
        MPSGraphTensor visible = graph.GreaterThan(graph.Minimum(graph.Channel(feeds[0], 3), graph.Channel(feeds[1], 3), name: null), zero, name: null);
        MPSGraphTensor valid = graph.LogicalAnd(graph.IsFinite(feeds[0], name: null), graph.IsFinite(feeds[1], name: null), name: null);
        MPSGraphTensor finite = graph.GreaterThan(graph.ReductionAnd(valid, 3, name: null), graph.Int(0), name: null);
        MPSGraphTensor covered = graph.LogicalAnd(visible, finite, name: null);
        MPSGraphTensor test = graph.Select(covered, graph.Colors(feeds[0]), zero, name: null);
        MPSGraphTensor reference = graph.Select(covered, graph.Colors(feeds[1]), zero, name: null);
        MPSGraphTensor coverage = graph.Cast(covered, MPSDataType.Float32, name: null);
        MPSGraphTensor delta = graph.Absolute(reference - test, name: null);
        MPSGraphTensor magnitudes = graph.Maximum(graph.Absolute(reference, name: null), graph.Absolute(test, name: null), name: null);
        MPSGraphTensor peak = graph.Maximum(graph.ReductionMaximum(magnitudes, [1, 2, 3], name: null), graph.Scalar(1d), name: null);
        MPSGraphTensor scaled = reference / peak;
        MPSGraphTensor residual = graph.Select(
            graph.IsFinite(delta, name: null), delta / peak, scaled - test / peak, name: null);
        MPSGraphTensor error = graph.ReductionSum(graph.Square(residual, name: null), [1, 2, 3], name: null);
        MPSGraphTensor energy = graph.ReductionSum(graph.Square(scaled, name: null), [1, 2, 3], name: null);
        MPSGraphTensor totals = graph.ConcatTensors([error, energy, peak, graph.ReductionSum(coverage, [1, 2, 3], name: null)], 3, name: null);
        return [graph.ConcatTensors([graph.ConcatTensors([delta, coverage], 3, name: null), graph.Broadcast(totals, [1, 1, Extent.Width, 4], name: null)], 1, name: null)];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Tallies {
    extension(MPSGraph graph) {
        internal MPSGraphTensor Binned(MPSGraphTensor index, int sentinel) => graph.Cast(graph.Select(graph.LessThan(index, graph.Scalar(0d), name: null), graph.Scalar(sentinel), index, name: null), MPSDataType.Int32, name: null);
    }
}
