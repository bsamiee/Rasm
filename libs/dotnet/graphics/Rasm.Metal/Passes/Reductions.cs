using System.Drawing;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Passes;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record CellCounts(PixelExtent Extent, PixelExtent Plot, int Planes) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Plot, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        (int count, int cells) = (Extent.Width * Extent.Height, Plot.Width * Plot.Height);
        MPSGraphTensor cell = graph.Binned(graph.Swap(graph.Shape(graph.Cut(feeds[0], 3, 0, Planes), [count, Planes]), 0, 1), cells);
        MPSGraphTensor plane = graph.Mul(graph.As(graph.CoordinateAlongAxis(0, [Planes, count], name: null), MPSDataType.Int32), graph.Int(cells + 1));
        MPSGraphTensor tallied = graph.Scatter(
            graph.Constant(1d, [Planes * count], MPSDataType.Int32), graph.Shape(graph.Add(cell, plane), [Planes * count]),
            [Planes * (cells + 1)], 0, MPSGraphScatterMode.Add, name: null);
        MPSGraphTensor kept = graph.As(graph.Cut(graph.Shape(tallied, [Planes, cells + 1]), 1, 0, cells), MPSDataType.Float32);
        MPSGraphTensor padded = graph.Pad(kept, MPSGraphPaddingMode.Constant, [0, 0], [4 - Planes, 0], 0d, name: null);
        return [graph.Shape(graph.Swap(padded, 0, 1), Targets[0].Shape)];
    }
}

internal sealed record ClusterMoments(PixelExtent Extent, int Count) : GraphPass {
    private const int Fields = 6;

    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4), new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(PixelExtent.Validated(Count, 2).ThrowIfFail(), 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor row = graph.As(graph.Shape(graph.CoordinateAlongAxis(0, [Extent.Height, Extent.Width], name: null), [count]), MPSDataType.Int32);
        MPSGraphTensor bucket = graph.Add(graph.Binned(graph.Plane(feeds[1], 0, count), Count), graph.Mul(row, graph.Int(Count + 1)));
        MPSGraphTensor members = graph.Shape(graph.Join([graph.Colors(feeds[0]), graph.Cut(feeds[1], 3, 1, 2), graph.Channel(feeds[1], 3)], 3), [count, Fields]);
        MPSGraphTensor rows = graph.Shape(
            graph.Scatter(members, bucket, [Extent.Height * (Count + 1), Fields], 0, MPSGraphScatterMode.Add, name: null), [Extent.Height, Count + 1, Fields]);
        MPSGraphTensor sums = graph.Cut(graph.Shape(graph.Sum(rows, 0), [Count + 1, Fields]), 0, 0, Count);
        MPSGraphTensor held = graph.Cut(sums, 1, Fields - 1, 1);
        MPSGraphTensor means = graph.DivNoNaN(graph.Cut(sums, 1, 0, Fields - 1), held);
        MPSGraphTensor shares = graph.DivNoNaN(held, graph.Sum(held, 0));
        MPSGraphTensor colors = graph.Join([graph.Cut(means, 1, 0, 3), shares], 1);
        MPSGraphTensor places = graph.Join([graph.Cut(means, 1, 3, 2), graph.Constant(0d, [Count, 2], MPSDataType.Float32)], 1);
        return [graph.Shape(graph.Join([colors, places], 0), Targets[0].Shape)];
    }
}

internal sealed record ReachHotspot(PixelExtent Extent, Rectangle Interior) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new(Extent, 4), new(Statistics.Bounds, 4), new(Statistics.Texel, 4)];
    internal override Seq<TensorImage> Targets => [new(Statistics.Bounds, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        MPSGraphTensor crop = graph.Cut(graph.Cut(feeds[0], 1, Interior.Top, Interior.Height), 2, Interior.Left, Interior.Width);
        MPSGraphTensor values = graph.DivNoNaN(graph.Channel(crop, 0), graph.Channel(crop, 3));
        MPSGraphTensor rows = graph.Shape(values, [Interior.Height, Interior.Width]);
        MPSGraphTensor peaks = graph.Shape(graph.ReductionMaximum(rows, [1], name: null), [Interior.Height]);
        MPSGraphTensor row = graph.Shape(graph.ReductionArgMaximum(peaks, 0, name: null), [1]);
        MPSGraphTensor column = graph.Shape(graph.ReductionArgMaximum(graph.Pick(rows, row), 1, name: null), [1]);
        MPSGraphTensor peak = graph.Pick(peaks, row);
        MPSGraphTensor totals = graph.Shape(graph.Cut(feeds[1], 2, 0, 1), [4]);
        MPSGraphTensor count = graph.Cut(totals, 0, 3, 1);
        MPSGraphTensor mean = graph.DivNoNaN(graph.Cut(totals, 0, 1, 1), graph.Mul(count, graph.Scalar(3d)));
        MPSGraphTensor quantile = graph.Plane(feeds[2], 0, 1);
        MPSGraphTensor place = graph.Join([column, row], 0);
        MPSGraphTensor center = graph.Add(graph.As(place, MPSDataType.Float32), graph.Values([Interior.Left + 0.5f, Interior.Top + 0.5f], MPSDataType.Float32));
        MPSGraphTensor unit = graph.Div(center, graph.Values<float>([Extent.Width, Extent.Height], MPSDataType.Float32));
        return [graph.Shape(graph.Join([unit, peak, count, quantile, mean, graph.Constant(0d, [2], MPSDataType.Float32)], 0), Targets[0].Shape)];
    }
}

internal sealed record FrameDifference(PixelExtent Extent) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4), new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(PixelExtent.Validated(Extent.Width, Extent.Height + 1).ThrowIfFail(), 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        MPSGraphTensor covered = graph.GreaterThan(graph.Min(graph.Channel(feeds[0], 3), graph.Channel(feeds[1], 3)), graph.Scalar(0d), name: null);
        (MPSGraphTensor test, MPSGraphTensor reference) =
            (graph.If(covered, graph.Colors(feeds[0]), graph.Scalar(0d)), graph.If(covered, graph.Colors(feeds[1]), graph.Scalar(0d)));
        MPSGraphTensor coverage = graph.As(covered, MPSDataType.Float32);
        MPSGraphTensor delta = graph.Absolute(graph.Sub(reference, test), name: null);
        MPSGraphTensor error = graph.Sum(graph.Square(delta, name: null), [1, 2, 3]);
        MPSGraphTensor energy = graph.Sum(graph.Square(reference, name: null), [1, 2, 3]);
        MPSGraphTensor peak = graph.Max(graph.ReductionMaximum(reference, [1, 2, 3], name: null), graph.ReductionMaximum(test, [1, 2, 3], name: null));
        MPSGraphTensor totals = graph.Join([error, energy, peak, graph.Sum(coverage, [1, 2, 3])], 3);
        return [graph.Join([graph.Join([delta, coverage], 3), graph.Expand(totals, [1, 1, Extent.Width, 4])], 1)];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Tallies {
    extension(MPSGraph graph) {
        internal MPSGraphTensor Binned(MPSGraphTensor index, int sentinel)
            => graph.As(graph.If(graph.LessThan(index, graph.Scalar(0d), name: null), graph.Scalar(sentinel), index), MPSDataType.Int32);
    }
}
