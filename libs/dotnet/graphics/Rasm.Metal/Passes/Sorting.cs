using System.Numerics;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SpanSort(PixelExtent Extent) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4), new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        MPSGraphTensor member = graph.Channel(feeds[1], 1);
        MPSGraphTensor previous = graph.Cut(graph.Pad(member, MPSGraphPaddingMode.Constant, [0, 0, 1, 0], [0, 0, 0, 0], 0d, name: null), 2, 0, Extent.Width);
        MPSGraphTensor starts = graph.Sub(graph.Scalar(1d), graph.Mul(member, previous));
        MPSGraphTensor span = graph.As(graph.CumulativeSum(starts, 2, exclusive: false, reverse: false, name: null), MPSDataType.Int64);
        MPSGraphTensor bits = graph.As(graph.ReinterpretCast(graph.Channel(feeds[1], 0), MPSDataType.Int32, name: null), MPSDataType.Int64);
        MPSGraphTensor lowest = graph.Constant(int.MinValue, MPSDataType.Int64);
        MPSGraphTensor ordered = graph.If(graph.LessThan(bits, graph.Constant(0d, MPSDataType.Int64), name: null), graph.Sub(lowest, bits), bits);
        MPSGraphTensor key = graph.Add(graph.Mul(span, graph.Constant(1L << 32, MPSDataType.Int64)), graph.Sub(ordered, lowest));
        return [graph.Reordered(feeds[0], Extent, graph.ArgSort(graph.Shape(key, [Extent.Height, Extent.Width]), 1, descending: false, name: null))];
    }
}

internal sealed record ChannelSort(PixelExtent Extent, int Channel, bool Descending) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) =>
        [graph.Reordered(feeds[0], Extent, graph.ArgSort(graph.Shape(graph.Channel(feeds[0], Channel), [Extent.Height, Extent.Width]), 1, Descending, name: null))];
}

internal sealed record AverageRanks(PixelExtent Extent) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor colors = graph.Shape(graph.Colors(feeds[0]), [count, 3]);
        MPSGraphTensor lanes = graph.Swap(graph.Join([colors, graph.Div(graph.Sum(colors, 1), graph.Scalar(3d))], 1), 0, 1);
        MPSGraphTensor order = graph.ArgSort(lanes, 1, descending: false, name: null);
        MPSGraphTensor sorted = graph.GatherAlongAxis(1, lanes, order, name: null);
        MPSGraphTensor position = graph.As(graph.CoordinateAlongAxis(1, [4, count], name: null), MPSDataType.Int32);
        MPSGraphTensor before = graph.Cut(graph.Pad(sorted, MPSGraphPaddingMode.Constant, [0, 1], [0, 0], double.NegativeInfinity, name: null), 1, 0, count);
        MPSGraphTensor after = graph.Cut(graph.Pad(sorted, MPSGraphPaddingMode.Constant, [0, 0], [0, 1], double.PositiveInfinity, name: null), 1, 1, count);
        MPSGraphTensor first = graph.CumulativeMaximum(graph.If(graph.NotEqualTo(sorted, before, name: null), position, graph.Int(0)), 1, exclusive: false, reverse: false, name: null);
        MPSGraphTensor last = graph.CumulativeMinimum(graph.If(graph.NotEqualTo(sorted, after, name: null), position, graph.Int(count - 1)), 1, exclusive: false, reverse: true, name: null);
        MPSGraphTensor shares = graph.Div(graph.As(graph.Add(graph.Add(first, last), graph.Int(1)), MPSDataType.Float32), graph.Scalar(2d * count));
        MPSGraphTensor placed = graph.ScatterAlongAxis(1, shares, order, [4, count], MPSGraphScatterMode.Set, name: null);
        return [graph.Shape(graph.Swap(placed, 0, 1), Targets[0].Shape)];
    }
}

internal sealed record PrefixSum(PixelExtent Extent, int Axis, bool Exclusive) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) => [graph.CumulativeSum(feeds[0], Axis + 1, Exclusive, reverse: false, name: null)];
}

internal sealed record Quantiles(PixelExtent Extent, int Count, int Depth) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4), new TensorImage(PixelExtent.Validated(1, 1).ThrowIfFail(), 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(PixelExtent.Validated(Count, 1).ThrowIfFail(), 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor level = graph.Plane(feeds[0], 0, count);
        MPSGraphTensor valid = graph.GreaterThan(graph.Plane(feeds[0], 3, count), graph.Scalar(0d), name: null);
        MPSGraphTensor total = graph.As(graph.Covered(valid), MPSDataType.Float32);
        MPSGraphTensor ranks = graph.Shape(feeds[1], [4]);
        Func<MPSGraphTensor, MPSGraphTensor> picked = Depth is 0 ? Ordered(graph, level, valid, total, count) : Extreme(graph, level, valid, total);
        return [graph.Shape(graph.Join([.. Enumerable.Range(0, Count).Select(at => graph.Texel(picked(graph.Cut(ranks, 0, at, 1)), total))], 0), Targets[0].Shape)];
    }

    private static Func<MPSGraphTensor, MPSGraphTensor> Ordered(MPSGraph graph, MPSGraphTensor level, MPSGraphTensor valid, MPSGraphTensor total, int count) {
        MPSGraphTensor sorted = graph.Sort(graph.If(valid, level, graph.Scalar(double.PositiveInfinity)), 0, descending: false, name: null);
        return rank => graph.Pick(sorted, graph.Index(graph.Position(total, rank), graph.Scalar(count - 1)));
    }

    private Func<MPSGraphTensor, MPSGraphTensor> Extreme(MPSGraph graph, MPSGraphTensor level, MPSGraphTensor valid, MPSGraphTensor total) {
        MPSGraphTensor upper = graph.Extremes(graph.If(valid, level, graph.Scalar(double.NegativeInfinity)), Depth);
        MPSGraphTensor lower = graph.Negative(graph.Extremes(graph.If(valid, graph.Negative(level, name: null), graph.Scalar(double.NegativeInfinity)), Depth), name: null);
        MPSGraphTensor deepest = graph.Scalar(Depth - 1);
        MPSGraphTensor last = graph.Sub(total, graph.Scalar(1d));
        return rank => graph.Position(total, rank) switch {
            var ascending => graph.If(
                graph.GreaterThanOrEqualTo(rank, graph.Scalar(0.5d), name: null),
                graph.Pick(upper, graph.Index(graph.Sub(last, ascending), deepest)),
                graph.Pick(lower, graph.Index(ascending, deepest))),
        };
    }
}

internal sealed record LevelPicks(PixelExtent Extent, int Count) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4), new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(PixelExtent.Validated(Count, 1).ThrowIfFail(), 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor valid = graph.GreaterThan(graph.Plane(feeds[1], 3, count), graph.Scalar(0d), name: null);
        MPSGraphTensor level = graph.If(valid, graph.Plane(feeds[1], 0, count), graph.Scalar(double.PositiveInfinity));
        MPSGraphTensor shares = graph.Values([.. Enumerable.Range(0, Count).Select(pick => (pick + 0.5f) / Count)], MPSDataType.Float32);
        MPSGraphTensor index = graph.As(graph.Floor(graph.Mul(shares, graph.As(graph.Covered(valid), MPSDataType.Float32)), name: null), MPSDataType.Int32);
        MPSGraphTensor place = graph.Pick(graph.ArgSort(level, 0, descending: false, name: null), index);
        MPSGraphTensor colors = graph.Pick(graph.Shape(graph.Colors(feeds[0]), [count, 3]), place);
        return [graph.Shape(graph.Join([colors, graph.Constant(1d, [Count, 1], MPSDataType.Float32)], 1), Targets[0].Shape)];
    }
}

internal sealed record OccupiedMeans(int Count) : GraphPass {
    private readonly PixelExtent strip = PixelExtent.Validated(Count, 1).ThrowIfFail();

    internal override Seq<TensorImage> Feeds => [new TensorImage(strip, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(strip, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        MPSGraphTensor means = graph.Shape(graph.Colors(feeds[0]), [Count, 3]);
        MPSGraphTensor share = graph.Shape(graph.Channel(feeds[0], 3), [Count, 1]);
        MPSGraphTensor largest = graph.Pick(means, graph.Shape(graph.ReductionArgMaximum(share, 0, name: null), [1]));
        MPSGraphTensor entries = graph.If(graph.Expand(graph.GreaterThan(share, graph.Scalar(0d), name: null), [Count, 3]), means, graph.Expand(largest, [Count, 3]));
        return [graph.Shape(graph.Join([entries, graph.Constant(1d, [Count, 1], MPSDataType.Float32)], 1), Targets[0].Shape)];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Sorting {
    internal static IO<Unit> Sorted(CommandScope scope, SortOrder order, MPSImage input, MPSImage destination) =>
        from extent in input.Colored
        from encoded in order.Switch((Scope: scope, Extent: extent, Input: input, Destination: destination),
            spans: static (state, spans) => (
                from keys in state.Scope.Scratch(state.Extent)
                from _ in state.Scope.Dispatch(
                    Parameters.Of(new SpansParameters {
                        Axis = spans.Metric.Axis, Style = spans.Style.Parameters, Luminance = spans.Working.Luminance, Low = spans.Low, High = spans.High, Descending = spans.Direction.Descending.Flag,
                    }).Called(ShaderCalls.Named(spans)),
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
         from mapped in scope.Dispatch(Parameters.Empty.Called(ShaderCalls.Named(scores)), destination, [ranks])
         select mapped).Bracket();

    private static int Depth(PixelExtent extent, Seq<float> ranks) {
        long count = (long)extent.Width * extent.Height;
        ulong depth = BitOperations.RoundUpToPowerOf2((ulong)ranks.Fold(1L, (deepest, rank) => long.Max(deepest, (long)Math.Ceiling(count * (double)float.Min(rank, 1f - rank)) + 1L)));
        return depth <= 1024 && (long)depth <= count ? (int)depth : 0;
    }

    extension(MPSGraph graph) {
        internal MPSGraphTensor Reordered(MPSGraphTensor image, PixelExtent extent, MPSGraphTensor order) =>
            graph.Shape(
                graph.GatherAlongAxis(1, graph.Shape(image, [extent.Height, extent.Width, 4]), graph.Expand(graph.Shape(order, [extent.Height, extent.Width, 1]), [extent.Height, extent.Width, 4]), name: null),
                [1, extent.Height, extent.Width, 4]);

        internal MPSGraphTensor Covered(MPSGraphTensor valid) => graph.Sum(graph.As(valid, MPSDataType.Int32), 0);

        internal MPSGraphTensor Extremes(MPSGraphTensor levels, int depth) => graph.Sort(graph.TopK(levels, 0, (nuint)depth, name: null)[0], 0, descending: true, name: null);

        internal MPSGraphTensor Position(MPSGraphTensor total, MPSGraphTensor rank) =>
            graph.Max(graph.Min(graph.Sub(graph.Ceil(graph.Mul(total, rank), name: null), graph.Scalar(1d)), graph.Sub(total, graph.Scalar(1d))), graph.Scalar(0d));

        internal MPSGraphTensor Index(MPSGraphTensor position, MPSGraphTensor upper) => graph.As(graph.Max(graph.Min(position, upper), graph.Scalar(0d)), MPSDataType.Int32);

        internal MPSGraphTensor Texel(MPSGraphTensor level, MPSGraphTensor total) {
            MPSGraphTensor held = graph.If(graph.GreaterThan(total, graph.Scalar(0d), name: null), level, graph.Scalar(0d));
            return graph.Join([held, held, held, total], 0);
        }
    }
}
