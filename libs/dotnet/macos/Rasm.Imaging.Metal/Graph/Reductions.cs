using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Metal.Graph;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record WeightedSums(PixelExtent Extent, int Count, bool Mean) : GraphOperation {
    internal override Seq<TensorImage> Feeds => toSeq(Enumerable.Repeat(new TensorImage(Extent, 4), Count));
    internal override Seq<TensorImage> Targets => [new TensorImage(PixelExtent.Validated(Count, 1).ThrowIfFail(), 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) =>
        [graph.ConcatTensors([.. feeds.Map(feed => {
            MPSGraphTensor weight = graph.Channel(feed, 3);
            MPSGraphTensor values = graph.ReductionSum(graph.Multiplication(graph.Colors(feed), weight, name: null), [1, 2], name: null);
            MPSGraphTensor total = graph.ReductionSum(weight, [1, 2], name: null);
            return graph.ConcatTensors([Mean ? graph.DivisionNoNaN(values, total, name: null) : values, total], 3, name: null);
        })], 2, name: null)];
}

internal sealed record CellCounts(PixelExtent Extent, PixelExtent Plot, int Planes) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Plot, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        (int count, int cells) = (Extent.Width * Extent.Height, Plot.Width * Plot.Height);
        MPSGraphTensor lanes = graph.Transpose(graph.Reshape(graph.Slice(feeds[0], 3, 0, Planes, name: null), [count, Planes], name: null), 0, 1, name: null);
        MPSGraphTensor cell = graph.Cast(graph.Select(graph.LessThan(lanes, graph.Scalar(0d), name: null), graph.Scalar(cells), lanes, name: null), MPSDataType.Int32, name: null);
        MPSGraphTensor plane = graph.Multiplication(
            graph.Cast(graph.CoordinateAlongAxis(0, [Planes, count], name: null), MPSDataType.Int32, name: null), graph.Constant(cells + 1, MPSDataType.Int32), name: null);
        MPSGraphTensor tallied = graph.Scatter(
            graph.Constant(1d, [Planes * count], MPSDataType.Float32),
            graph.Reshape(graph.Addition(cell, plane, name: null), [Planes * count], name: null),
            [Planes * (cells + 1)], 0, MPSGraphScatterMode.Add, name: null);
        MPSGraphTensor kept = graph.Slice(graph.Reshape(tallied, [Planes, cells + 1], name: null), 1, 0, cells, name: null);
        MPSGraphTensor padded = graph.Pad(kept, MPSGraphPaddingMode.Constant, [0, 0], [4 - Planes, 0], 0d, name: null);
        return [graph.Reshape(graph.Transpose(padded, 0, 1, name: null), Targets[0].Shape, name: null)];
    }
}

internal sealed record ClusterMoments(PixelExtent Extent, int Count) : GraphOperation {
    private const int Fields = 6;

    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4), new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(PixelExtent.Validated(Count, 2).ThrowIfFail(), 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor label = graph.Plane(feeds[1], 0, count);
        MPSGraphTensor index = graph.Cast(graph.Select(graph.LessThan(label, graph.Scalar(0d), name: null), graph.Scalar(Count), label, name: null), MPSDataType.Int32, name: null);
        MPSGraphTensor members = graph.Reshape(
            graph.ConcatTensors([graph.Colors(feeds[0]), graph.Slice(feeds[1], 3, 1, 2, name: null), graph.Channel(feeds[1], 3)], 3, name: null), [count, Fields], name: null);
        MPSGraphTensor sums = graph.Slice(
            graph.Scatter(members, index, [Count + 1, Fields], 0, MPSGraphScatterMode.Add, name: null), 0, 0, Count, name: null);
        MPSGraphTensor held = graph.Slice(sums, 1, Fields - 1, 1, name: null);
        MPSGraphTensor means = graph.DivisionNoNaN(graph.Slice(sums, 1, 0, Fields - 1, name: null), held, name: null);
        MPSGraphTensor shares = graph.DivisionNoNaN(held, graph.ReductionSum(held, 0, name: null), name: null);
        MPSGraphTensor colors = graph.ConcatTensors([graph.Slice(means, 1, 0, 3, name: null), shares], 1, name: null);
        MPSGraphTensor places = graph.ConcatTensors([graph.Slice(means, 1, 3, 2, name: null), graph.Constant(0d, [Count, 2], MPSDataType.Float32)], 1, name: null);
        return [graph.Reshape(graph.ConcatTensors([colors, places], 0, name: null), Targets[0].Shape, name: null)];
    }
}

internal sealed record FrameDifference(PixelExtent Extent) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4), new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(PixelExtent.Validated(Extent.Width, Extent.Height + 1).ThrowIfFail(), 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        (MPSGraphTensor test, MPSGraphTensor reference) = (graph.Colors(feeds[0]), graph.Colors(feeds[1]));
        MPSGraphTensor delta = graph.Absolute(graph.Subtraction(reference, test, name: null), name: null);
        MPSGraphTensor opaque = graph.Constant(1d, [1, Extent.Height, Extent.Width, 1], MPSDataType.Float32);
        MPSGraphTensor error = graph.ReductionSum(graph.Square(delta, name: null), [1, 2, 3], name: null);
        MPSGraphTensor energy = graph.ReductionSum(graph.Square(reference, name: null), [1, 2, 3], name: null);
        MPSGraphTensor peak = graph.Maximum(graph.ReductionMaximum(reference, [1, 2, 3], name: null), graph.ReductionMaximum(test, [1, 2, 3], name: null), name: null);
        MPSGraphTensor totals = graph.ConcatTensors([error, energy, peak, graph.Constant(1d, [1, 1, 1, 1], MPSDataType.Float32)], 3, name: null);
        return [graph.ConcatTensors(
            [graph.ConcatTensors([delta, opaque], 3, name: null), graph.Broadcast(totals, [1, 1, Extent.Width, 4], name: null)], 1, name: null)];
    }
}

internal sealed record ChannelPlanes(PixelExtent Extent, bool Joined) : GraphOperation {
    internal override Seq<TensorImage> Feeds => Joined ? Planes : Colors;
    internal override Seq<TensorImage> Targets => Joined ? Colors : Planes;

    private Seq<TensorImage> Colors => [new TensorImage(Extent, 4)];
    private Seq<TensorImage> Planes => toSeq(Enumerable.Repeat(new TensorImage(Extent, 1), 4));

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) =>
        Joined ? [graph.ConcatTensors([.. feeds], 3, name: null)] : toSeq(Enumerable.Range(0, 4)).Map(channel => graph.Channel(feeds[0], channel));
}

internal sealed record ToneLattice(PixelExtent Extent, int Pitch, int Slices, double CellSigma, double SurroundSigma) : GraphOperation {
    internal PixelExtent Grid => PixelExtent.Validated((Extent.Width + Pitch - 1) / Pitch, (Extent.Height + Pitch - 1) / Pitch).ThrowIfFail();

    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Grid, 2 * Slices), new TensorImage(Grid, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        (PixelExtent grid, int count) = (Grid, Extent.Width * Extent.Height);
        int cells = grid.Width * grid.Height;
        MPSGraphTensor stop = graph.Plane(feeds[0], 2, count);
        MPSGraphTensor slice = graph.Floor(stop, name: null);
        MPSGraphTensor weight = graph.Plane(feeds[0], 1, count);
        MPSGraphTensor above = graph.Multiplication(weight, graph.Subtraction(stop, slice, name: null), name: null);
        MPSGraphTensor below = graph.Subtraction(weight, above, name: null);
        MPSGraphTensor lower = graph.Addition(graph.Addition(
                graph.Multiplication(graph.Cast(slice, MPSDataType.Int32, name: null), graph.Constant(cells, MPSDataType.Int32), name: null),
                graph.Multiplication(Cells(graph, 0), graph.Constant(grid.Width, MPSDataType.Int32), name: null), name: null),
            Cells(graph, 1), name: null);
        MPSGraphTensor levels = graph.Reshape(feeds[0], [count, 4], name: null);
        MPSGraphTensor shares = graph.Reshape(graph.ConcatTensors([below, above], 0, name: null), [2 * count, 1], name: null);
        MPSGraphTensor logs = graph.Slice(graph.ConcatTensors([levels, levels], 0, name: null), 1, 0, 1, name: null);
        MPSGraphTensor splatted = graph.Scatter(
            graph.ConcatTensors([graph.Multiplication(logs, shares, name: null), shares], 1, name: null),
            graph.ConcatTensors([lower, graph.Addition(lower, graph.Constant(cells, MPSDataType.Int32), name: null)], 0, name: null),
            [Slices * cells, 2], 0, MPSGraphScatterMode.Add, name: null);
        MPSGraphTensor lattice = graph.Reshape(splatted, [Slices, grid.Height, grid.Width, 2], name: null);
        MPSGraphTensor summed = Blur(graph, graph.ReductionSum(lattice, 0, name: null), 1, SurroundSigma);
        MPSGraphTensor blurred = graph.Transpose(graph.Reshape(Blur(graph, lattice, Slices, CellSigma), [Slices, 2, grid.Height, grid.Width], name: null), [2, 3, 0, 1], name: null);
        return [
            graph.Reshape(blurred, Targets[0].Shape, name: null),
            graph.Pad(graph.Transpose(summed, [3, 1, 2, 0], name: null), MPSGraphPaddingMode.Constant, [0, 0, 0, 0], [0, 0, 0, 2], 0d, name: null),
        ];
    }

    private MPSGraphTensor Cells(MPSGraph graph, int axis) =>
        graph.Cast(
            graph.Floor(
                graph.Division(
                    graph.Cast(graph.Reshape(graph.CoordinateAlongAxis(axis, [Extent.Height, Extent.Width], name: null), [Extent.Width * Extent.Height], name: null), MPSDataType.Float32, name: null),
                    graph.Scalar(Pitch), name: null),
                name: null),
            MPSDataType.Int32, name: null);

    private MPSGraphTensor Blur(MPSGraph graph, MPSGraphTensor lattice, int slices, double sigma) {
        ImmutableArray<double> taps = Gaussian.Kernel(sigma).ThrowIfFail();
        MPSGraphTensor weights = graph.Values<float>([.. taps.Select(static tap => (float)tap)], MPSDataType.Float32);
        MPSGraphTensor planes = graph.Reshape(graph.Transpose(lattice, [0, 3, 1, 2], name: null), [2 * slices, Grid.Height, Grid.Width, 1], name: null);
        MPSGraphTensor across = graph.Convolved(planes, graph.Reshape(weights, [1, taps.Length, 1, 1], name: null), taps.Length / 2, 0);
        return graph.Convolved(across, graph.Reshape(weights, [taps.Length, 1, 1, 1], name: null), 0, taps.Length / 2);
    }
}
