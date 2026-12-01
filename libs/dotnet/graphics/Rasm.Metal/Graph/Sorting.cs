using System.Numerics;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Encoding;
using Rasm.Metal.PerformanceShaders;

namespace Rasm.Metal.Graph;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SpanSort(PixelExtent Extent) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4), new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        MPSGraphTensor member = graph.Channel(feeds[1], 1);
        MPSGraphTensor previous = graph.Slice(graph.Pad(member, MPSGraphPaddingMode.Constant, [0, 0, 1, 0], [0, 0, 0, 0], 0d, name: null), 2, 0, Extent.Width, name: null);
        MPSGraphTensor starts = graph.Subtraction(graph.Scalar(1d), graph.Multiplication(member, previous, name: null), name: null);
        MPSGraphTensor span = graph.Cast(graph.CumulativeSum(starts, 2, exclusive: false, reverse: false, name: null), MPSDataType.Int64, name: null);
        MPSGraphTensor bits = graph.Cast(graph.ReinterpretCast(graph.Channel(feeds[1], 0), MPSDataType.Int32, name: null), MPSDataType.Int64, name: null);
        MPSGraphTensor lowest = graph.Constant(int.MinValue, MPSDataType.Int64);
        MPSGraphTensor ordered = graph.Select(
            graph.LessThan(bits, graph.Constant(0d, MPSDataType.Int64), name: null), graph.Subtraction(lowest, bits, name: null), bits, name: null);
        MPSGraphTensor key = graph.Addition(
            graph.Multiplication(span, graph.Constant(1L << 32, MPSDataType.Int64), name: null), graph.Subtraction(ordered, lowest, name: null), name: null);
        return [graph.Reordered(feeds[0], Extent, graph.ArgSort(graph.Reshape(key, [Extent.Height, Extent.Width], name: null), 1, descending: false, name: null))];
    }
}

internal sealed record ChannelSort(PixelExtent Extent, int Channel, bool Descending) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) =>
        [graph.Reordered(feeds[0], Extent, graph.ArgSort(graph.Reshape(graph.Channel(feeds[0], Channel), [Extent.Height, Extent.Width], name: null), 1, Descending, name: null))];
}

internal sealed record AverageRanks(PixelExtent Extent) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor colors = graph.Reshape(graph.Colors(feeds[0]), [count, 3], name: null);
        MPSGraphTensor mean = graph.Division(graph.ReductionSum(colors, 1, name: null), graph.Scalar(3d), name: null);
        MPSGraphTensor lanes = graph.Transpose(graph.ConcatTensors([colors, mean], 1, name: null), 0, 1, name: null);
        MPSGraphTensor order = graph.ArgSort(lanes, 1, descending: false, name: null);
        MPSGraphTensor sorted = graph.GatherAlongAxis(1, lanes, order, name: null);
        MPSGraphTensor position = graph.Cast(graph.CoordinateAlongAxis(1, [4, count], name: null), MPSDataType.Int32, name: null);
        MPSGraphTensor before = graph.Slice(graph.Pad(sorted, MPSGraphPaddingMode.Constant, [0, 1], [0, 0], double.NegativeInfinity, name: null), 1, 0, count, name: null);
        MPSGraphTensor after = graph.Slice(graph.Pad(sorted, MPSGraphPaddingMode.Constant, [0, 0], [0, 1], double.PositiveInfinity, name: null), 1, 1, count, name: null);
        MPSGraphTensor first = graph.CumulativeMaximum(
            graph.Select(graph.NotEqualTo(sorted, before, name: null), position, graph.Constant(0d, MPSDataType.Int32), name: null), 1, exclusive: false, reverse: false, name: null);
        MPSGraphTensor last = graph.CumulativeMinimum(
            graph.Select(graph.NotEqualTo(sorted, after, name: null), position, graph.Constant(count - 1, MPSDataType.Int32), name: null), 1, exclusive: false, reverse: true, name: null);
        MPSGraphTensor shares = graph.Division(
            graph.Cast(graph.Addition(graph.Addition(first, last, name: null), graph.Constant(1d, MPSDataType.Int32), name: null), MPSDataType.Float32, name: null),
            graph.Scalar(2d * count), name: null);
        MPSGraphTensor placed = graph.ScatterAlongAxis(1, shares, order, [4, count], MPSGraphScatterMode.Set, name: null);
        return [graph.Reshape(graph.Transpose(placed, 0, 1, name: null), Targets[0].Shape, name: null)];
    }
}

internal sealed record PrefixSum(PixelExtent Extent, int Axis, bool Exclusive) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) => [graph.CumulativeSum(feeds[0], Axis + 1, Exclusive, reverse: false, name: null)];
}

internal sealed record Quantiles(PixelExtent Extent, int Count, int Depth) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4), new TensorImage(PixelExtent.Validated(1, 1).ThrowIfFail(), 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(PixelExtent.Validated(Count, 1).ThrowIfFail(), 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor level = graph.Plane(feeds[0], 0, count);
        MPSGraphTensor valid = graph.GreaterThan(graph.Plane(feeds[0], 3, count), graph.Scalar(0d), name: null);
        MPSGraphTensor total = graph.Cast(graph.Covered(valid), MPSDataType.Float32, name: null);
        MPSGraphTensor ranks = graph.Reshape(feeds[1], [4], name: null);
        Func<MPSGraphTensor, MPSGraphTensor> picked = Depth is 0 ? Ordered(graph, level, valid, total, count) : Extreme(graph, level, valid, total);
        return [graph.Reshape(
            graph.ConcatTensors([.. Enumerable.Range(0, Count).Select(at => graph.Texel(picked(graph.Slice(ranks, 0, at, 1, name: null)), total))], 0, name: null),
            Targets[0].Shape, name: null)];
    }

    private static Func<MPSGraphTensor, MPSGraphTensor> Ordered(MPSGraph graph, MPSGraphTensor level, MPSGraphTensor valid, MPSGraphTensor total, int count) {
        MPSGraphTensor sorted = graph.Sort(graph.Select(valid, level, graph.Scalar(double.PositiveInfinity), name: null), 0, descending: false, name: null);
        return rank => graph.Gather(sorted, graph.Index(graph.Position(total, rank), graph.Scalar(count - 1)), 0, 0, name: null);
    }

    private Func<MPSGraphTensor, MPSGraphTensor> Extreme(MPSGraph graph, MPSGraphTensor level, MPSGraphTensor valid, MPSGraphTensor total) {
        MPSGraphTensor upper = graph.Extremes(graph.Select(valid, level, graph.Scalar(double.NegativeInfinity), name: null), Depth);
        MPSGraphTensor lower = graph.Negative(graph.Extremes(graph.Select(valid, graph.Negative(level, name: null), graph.Scalar(double.NegativeInfinity), name: null), Depth), name: null);
        MPSGraphTensor deepest = graph.Scalar(Depth - 1);
        MPSGraphTensor last = graph.Subtraction(total, graph.Scalar(1d), name: null);
        return rank => graph.Position(total, rank) switch {
            var ascending => graph.Select(
                graph.GreaterThanOrEqualTo(rank, graph.Scalar(0.5d), name: null),
                graph.Gather(upper, graph.Index(graph.Subtraction(last, ascending, name: null), deepest), 0, 0, name: null),
                graph.Gather(lower, graph.Index(ascending, deepest), 0, 0, name: null),
                name: null),
        };
    }
}

internal sealed record LevelPicks(PixelExtent Extent, int Count) : GraphOperation {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4), new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(PixelExtent.Validated(Count, 1).ThrowIfFail(), 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor covered = graph.Plane(feeds[1], 3, count);
        MPSGraphTensor level = graph.Select(
            graph.GreaterThan(covered, graph.Scalar(0d), name: null), graph.Plane(feeds[1], 0, count), graph.Scalar(double.PositiveInfinity), name: null);
        MPSGraphTensor shares = graph.Values([.. Enumerable.Range(0, Count).Select(pick => (pick + 0.5f) / Count)], MPSDataType.Float32);
        MPSGraphTensor total = graph.Cast(graph.Covered(graph.GreaterThan(covered, graph.Scalar(0d), name: null)), MPSDataType.Float32, name: null);
        MPSGraphTensor index = graph.Cast(graph.Floor(graph.Multiplication(shares, total, name: null), name: null), MPSDataType.Int32, name: null);
        MPSGraphTensor place = graph.Gather(graph.ArgSort(level, 0, descending: false, name: null), index, 0, 0, name: null);
        MPSGraphTensor colors = graph.Gather(graph.Reshape(graph.Colors(feeds[0]), [count, 3], name: null), place, 0, 0, name: null);
        return [graph.Reshape(graph.ConcatTensors([colors, graph.Constant(1d, [Count, 1], MPSDataType.Float32)], 1, name: null), Targets[0].Shape, name: null)];
    }
}

internal sealed record OccupiedMeans(int Count) : GraphOperation {
    private readonly PixelExtent strip = PixelExtent.Validated(Count, 1).ThrowIfFail();

    internal override Seq<TensorImage> Feeds => [new TensorImage(strip, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(strip, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        MPSGraphTensor means = graph.Reshape(graph.Colors(feeds[0]), [Count, 3], name: null);
        MPSGraphTensor share = graph.Reshape(graph.Channel(feeds[0], 3), [Count, 1], name: null);
        MPSGraphTensor largest = graph.Gather(means, graph.Reshape(graph.ReductionArgMaximum(share, 0, name: null), [1], name: null), 0, 0, name: null);
        MPSGraphTensor occupied = graph.Broadcast(graph.GreaterThan(share, graph.Scalar(0d), name: null), [Count, 3], name: null);
        MPSGraphTensor entries = graph.Select(occupied, means, graph.Broadcast(largest, [Count, 3], name: null), name: null);
        return [graph.Reshape(graph.ConcatTensors([entries, graph.Constant(1d, [Count, 1], MPSDataType.Float32)], 1, name: null), Targets[0].Shape, name: null)];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Sorting {
    private const int Deepest = 1024;

    internal static IO<Unit> Sorted(CommandScope scope, SortOrder order, MPSImage input, MPSImage destination) =>
        from extent in input.Colored
        from encoded in order.Switch((Scope: scope, Extent: extent, Input: input, Destination: destination),
            spans: static (state, spans) => (
                from keys in state.Scope.Scratch(state.Extent)
                from _ in state.Scope.Dispatch(
                    Parameters.Of(new SpansParameters {
                        Axis = spans.Metric.Axis, Style = spans.Style.Parameters, Luminance = spans.Working.Luminance, Low = spans.Low, High = spans.High, Descending = spans.Direction.Descending.Flag,
                    }).Called(Calls.Named(spans)),
                    keys, [state.Input])
                from sorted in state.Scope.Execute(new SpanSort(state.Extent), [state.Input, keys], [state.Destination])
                select sorted).Bracket(),
            keyed: static (state, keyed) => state.Scope.Execute(new ChannelSort(state.Extent, keyed.Channel, keyed.Descending), [state.Input], [state.Destination]))
        select encoded;

    internal static IO<Unit> Ranked(CommandScope scope, Seq<float> ranks, PixelExtent extent, MPSImage levels, MPSImage destination) =>
        (from texel in IO.lift(Fault.Unless(ranks.Count is >= 1 and <= 4 && ranks.ForAll(static rank => rank is >= 0f and <= 1f), ImagingReason.Range, ranks).Bind(static _ => PixelExtent.Validated(1, 1)))
         from held in scope.Scratch(texel)
         from written in scope.Dispatch(new SignalColor { Color = new Vector4([.. ranks.Concat(Enumerable.Repeat(0f, 4 - ranks.Count))]) }, held, [])
         from ranked in scope.Execute(new Quantiles(extent, ranks.Count, Depth(extent, ranks)), [levels, held], [destination])
         select ranked).Bracket();

    internal static IO<Unit> Accumulate(CommandScope scope, ImageFilter.CumulativeSum sum, PixelExtent extent, MPSImage source, MPSImage destination) =>
        from _ in IO.lift(Fault.Unless(sum.Axis is 0 or 1, ImagingReason.Range, sum.Axis))
        from summed in scope.Execute(new PrefixSum(extent, sum.Axis, sum.Exclusive), [source], [destination])
        select summed;

    internal static IO<Unit> Score(CommandScope scope, ImageFilter.NormalScores scores, PixelExtent extent, MPSImage source, MPSImage destination) =>
        (from ranks in scope.Scratch(extent)
         from ranked in scope.Execute(new AverageRanks(extent), [source], [ranks])
         from mapped in scope.Dispatch(Parameters.Empty.Called(Calls.Named(scores)), destination, [ranks])
         select mapped).Bracket();

    private static int Depth(PixelExtent extent, Seq<float> ranks) {
        long count = (long)extent.Width * extent.Height;
        ulong depth = BitOperations.RoundUpToPowerOf2((ulong)ranks.Fold(1L, (deepest, rank) => long.Max(deepest, (long)Math.Ceiling(count * (double)float.Min(rank, 1f - rank)) + 1L)));
        return depth <= Deepest && (long)depth <= count ? (int)depth : 0;
    }

    extension(MPSGraph graph) {
        internal MPSGraphTensor Reordered(MPSGraphTensor image, PixelExtent extent, MPSGraphTensor order) =>
            graph.Reshape(
                graph.GatherAlongAxis(
                    1,
                    graph.Reshape(image, [extent.Height, extent.Width, 4], name: null),
                    graph.Broadcast(graph.Reshape(order, [extent.Height, extent.Width, 1], name: null), [extent.Height, extent.Width, 4], name: null),
                    name: null),
                [1, extent.Height, extent.Width, 4], name: null);

        internal MPSGraphTensor Covered(MPSGraphTensor valid) => graph.ReductionSum(graph.Cast(valid, MPSDataType.Int32, name: null), 0, name: null);

        internal MPSGraphTensor Extremes(MPSGraphTensor levels, int depth) => graph.Sort(graph.TopK(levels, 0, (nuint)depth, name: null)[0], 0, descending: true, name: null);

        internal MPSGraphTensor Position(MPSGraphTensor total, MPSGraphTensor rank) =>
            graph.Maximum(
                graph.Minimum(
                    graph.Subtraction(graph.Ceil(graph.Multiplication(total, rank, name: null), name: null), graph.Scalar(1d), name: null),
                    graph.Subtraction(total, graph.Scalar(1d), name: null), name: null),
                graph.Scalar(0d), name: null);

        internal MPSGraphTensor Index(MPSGraphTensor position, MPSGraphTensor upper) =>
            graph.Cast(graph.Maximum(graph.Minimum(position, upper, name: null), graph.Scalar(0d), name: null), MPSDataType.Int32, name: null);

        internal MPSGraphTensor Texel(MPSGraphTensor level, MPSGraphTensor total) {
            MPSGraphTensor held = graph.Select(graph.GreaterThan(total, graph.Scalar(0d), name: null), level, graph.Scalar(0d), name: null);
            return graph.ConcatTensors([held, held, held, total], 0, name: null);
        }
    }
}
