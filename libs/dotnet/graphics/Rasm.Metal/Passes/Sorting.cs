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
        MPSGraphTensor phase = graph.As(graph.Channel(feeds[1], 2), MPSDataType.Int64);
        MPSGraphTensor group = graph.Add(graph.Add(span, span), phase);
        MPSGraphTensor key = graph.Add(graph.Mul(group, graph.Constant(1L << 32, MPSDataType.Int64)), graph.FloatOrder(graph.Channel(feeds[1], 0)));
        return [graph.Reordered(feeds[0], Extent, graph.ArgSort(graph.Shape(key, [Extent.Height, Extent.Width]), 1, descending: false, name: null))];
    }
}

internal sealed record ChannelSort(PixelExtent Extent, int Channel, bool Descending) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        MPSGraphTensor values = graph.Shape(graph.Channel(feeds[0], Channel), [Extent.Height, Extent.Width]);
        MPSGraphTensor columns = graph.As(graph.CoordinateAlongAxis(1, [1, Extent.Width], name: null), MPSDataType.Int64);
        MPSGraphTensor primary = graph.Mul(graph.FloatOrder(values), graph.Constant(Extent.Width, MPSDataType.Int64));
        MPSGraphTensor key = Descending ? graph.Sub(primary, columns) : graph.Add(primary, columns);
        return [graph.Reordered(feeds[0], Extent, graph.ArgSort(key, 1, Descending, name: null))];
    }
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
        MPSGraphTensor rank = graph.Add(graph.Add(first, last), graph.Int(1));
        MPSGraphTensor tail = graph.If(
            graph.LessThan(rank, graph.Int(count), name: null),
            graph.Negative(rank, name: null),
            graph.Sub(graph.Int(2 * count), rank));
        MPSGraphTensor probabilities = graph.Div(graph.As(tail, MPSDataType.Float32), graph.Scalar(2d * count));
        MPSGraphTensor placed = graph.ScatterAlongAxis(1, probabilities, order, [4, count], MPSGraphScatterMode.Set, name: null);
        return [graph.Shape(graph.Swap(placed, 0, 1), Targets[0].Shape)];
    }
}

internal sealed record PrefixSum(PixelExtent Extent, int Axis, bool Exclusive) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Extent, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) => [graph.CumulativeSum(feeds[0], Axis + 1, Exclusive, reverse: false, name: null)];
}

internal sealed record Quantiles(PixelExtent Extent, PixelExtent Strip, int Depth) : GraphPass {
    internal override Seq<TensorImage> Feeds => [new TensorImage(Extent, 4), new TensorImage(Strip, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(Strip, 4)];

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor level = graph.Plane(feeds[0], 0, count);
        MPSGraphTensor valid = graph.GreaterThan(graph.Plane(feeds[0], 3, count), graph.Scalar(0d), name: null);
        MPSGraphTensor total = graph.Covered(valid);
        MPSGraphTensor ranks = graph.Plane(feeds[1], 0, Strip.Width);
        MPSGraphTensor ascending = graph.RankIndex(total, ranks, nearestRank: true);
        MPSGraphTensor picked = Depth is 0 ? Ordered(graph, level, valid, ascending) : Extreme(graph, level, valid, total, ranks, ascending);
        MPSGraphTensor held = graph.If(graph.GreaterThan(total, graph.Int(0), name: null), picked, graph.Scalar(0d));
        MPSGraphTensor values = graph.Shape(held, [Strip.Width, 1]);
        MPSGraphTensor coverage = graph.Expand(graph.Shape(graph.As(total, MPSDataType.Float32), [1, 1]), [Strip.Width, 1]);
        return [graph.Shape(graph.Join([values, values, values, coverage], 1), Targets[0].Shape)];
    }

    private static MPSGraphTensor Ordered(MPSGraph graph, MPSGraphTensor level, MPSGraphTensor valid, MPSGraphTensor ascending) {
        MPSGraphTensor sorted = graph.Sort(graph.If(valid, level, graph.Scalar(double.PositiveInfinity)), 0, descending: false, name: null);
        return graph.Pick(sorted, ascending);
    }

    private MPSGraphTensor Extreme(MPSGraph graph, MPSGraphTensor level, MPSGraphTensor valid, MPSGraphTensor total, MPSGraphTensor ranks, MPSGraphTensor ascending) {
        MPSGraphTensor upper = graph.Sort(graph.TopK(graph.If(valid, level, graph.Scalar(double.NegativeInfinity)), 0, (nuint)Depth, name: null)[0], 0, descending: true, name: null);
        MPSGraphTensor lower = graph.Sort(graph.BottomK(graph.If(valid, level, graph.Scalar(double.PositiveInfinity)), 0, (nuint)Depth, name: null)[0], 0, descending: false, name: null);
        MPSGraphTensor deepest = graph.Int(Depth - 1);
        MPSGraphTensor descending = graph.Sub(graph.Sub(total, graph.Int(1)), ascending);
        return graph.If(
            graph.GreaterThanOrEqualTo(ranks, graph.Scalar(0.5d), name: null),
            graph.Pick(upper, graph.Max(graph.Min(descending, deepest), graph.Int(0))),
            graph.Pick(lower, graph.Min(ascending, deepest)));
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
        MPSGraphTensor index = graph.RankIndex(graph.Covered(valid), shares, nearestRank: false);
        MPSGraphTensor place = graph.Pick(graph.ArgSort(level, 0, descending: false, name: null), index);
        MPSGraphTensor colors = graph.Pick(graph.Shape(graph.Colors(feeds[0]), [count, 3]), place);
        return [graph.Shape(graph.Join([colors, graph.Constant(1d, [Count, 1], MPSDataType.Float32)], 1), Targets[0].Shape)];
    }
}

internal sealed record OccupiedMeans(int Count) : GraphPass {
    private readonly PixelExtent _strip = PixelExtent.Validated(Count, 1).ThrowIfFail();

    internal override Seq<TensorImage> Feeds => [new TensorImage(_strip, 4)];
    internal override Seq<TensorImage> Targets => [new TensorImage(_strip, 4)];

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
                    Parameters.Of(new Spans_parameters {
                        axis = spans.Metric.Axis, style = spans.Style.Parameters, luminance = spans.Working.Luminance, low = spans.Low, high = spans.High, @descending = spans.Direction.Descending.Flag,
                    }).Called(ShaderCalls.Named(spans)),
                    keys, [state.Input])
                from sorted in state.Scope.Execute(new SpanSort(state.Extent), [state.Input, keys], [state.Destination])
                select sorted).Bracket(),
            keyed: static (state, keyed) => state.Scope.Execute(new ChannelSort(state.Extent, keyed.Channel, keyed.Descending), [state.Input], [state.Destination]))
        select encoded;

    internal static IO<Unit> Ranked(CommandScope scope, Seq<float> ranks, PixelExtent extent, MPSImage levels, MPSImage destination) =>
        (from strip in IO.lift(PixelExtent.Validated(ranks.Count, 1).Bind(TexturePool.Bounded))
         from validated in IO.lift(Fault.Unless(ranks.ForAll(static rank => rank is >= 0f and <= 1f), ImagingReason.Range, ranks))
         from held in scope.Table(PixelTable.Row([.. ranks.Map(static rank => new Vector4(rank, 0f, 0f, 0f))]))
         from ranked in scope.Execute(new Quantiles(extent, strip, Depth(extent, ranks)), [levels, held], [destination])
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
        internal MPSGraphTensor FloatOrder(MPSGraphTensor values) {
            MPSGraphTensor bits = graph.As(graph.ReinterpretCast(values, MPSDataType.Int32, name: null), MPSDataType.Int64);
            MPSGraphTensor lowest = graph.Constant(int.MinValue, MPSDataType.Int64);
            MPSGraphTensor ordered = graph.If(graph.LessThan(bits, graph.Constant(0d, MPSDataType.Int64), name: null), graph.Sub(lowest, bits), bits);
            return graph.Sub(ordered, lowest);
        }

        internal MPSGraphTensor Reordered(MPSGraphTensor image, PixelExtent extent, MPSGraphTensor order) =>
            graph.Shape(
                graph.GatherAlongAxis(1, graph.Shape(image, [extent.Height, extent.Width, 4]), graph.Expand(graph.Shape(order, [extent.Height, extent.Width, 1]), [extent.Height, extent.Width, 4]), name: null),
                [1, extent.Height, extent.Width, 4]);

        internal MPSGraphTensor Covered(MPSGraphTensor valid) => graph.Sum(graph.As(valid, MPSDataType.Int32), 0);

        internal MPSGraphTensor RankIndex(MPSGraphTensor total, MPSGraphTensor ranks, bool nearestRank) {
            const int FractionBits = 23;
            const int ExponentBits = 8;
            const int Bias = (1 << (ExponentBits - 1)) - 1;
            const int LeadingBit = 1 << FractionBits;
            MPSGraphTensor bits = graph.ReinterpretCast(ranks, MPSDataType.Int32, name: null);
            MPSGraphTensor exponent = graph.BitwiseAnd(graph.BitwiseRightShift(bits, graph.Int(FractionBits), name: null), graph.Int((1 << ExponentBits) - 1), name: null);
            MPSGraphTensor significand = graph.BitwiseOr(graph.BitwiseAnd(bits, graph.Int(LeadingBit - 1), name: null), graph.Int(LeadingBit), name: null);
            MPSGraphTensor shift = graph.Min(graph.Sub(graph.Int(Bias + FractionBits), exponent), graph.Int((sizeof(long) * 8) - 1));
            MPSGraphTensor product = graph.Mul(graph.As(total, MPSDataType.Int64), graph.As(significand, MPSDataType.Int64));
            MPSGraphTensor numerator = nearestRank ? graph.Max(graph.Sub(product, graph.Constant(1d, MPSDataType.Int64)), graph.Constant(0d, MPSDataType.Int64)) : product;
            MPSGraphTensor raw = graph.As(graph.BitwiseRightShift(numerator, graph.As(shift, MPSDataType.Int64), name: null), MPSDataType.Int32);
            return graph.Min(raw, graph.Max(graph.Sub(total, graph.Int(1)), graph.Int(0)));
        }
    }
}
