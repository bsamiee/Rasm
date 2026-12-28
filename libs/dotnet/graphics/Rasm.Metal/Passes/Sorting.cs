using System.Numerics;
using System.Runtime.CompilerServices;
using Metal;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record RowSort(PixelExtent Extent, Option<(int Index, bool Descending)> Channel)
    : GraphPass(Channel.IsSome ? [new(Extent)] : [new(Extent), new(Extent)], [new(Extent)]) {
    internal override long Operations => 1L << 4;

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds)
        => Channel.Match(
            Some: key => Seq(graph.Reordered(feeds[0], Extent, graph.FloatOrder(graph.Channel(feeds[0], key.Index)), key.Descending)),
            None: () => Seq(graph.Reordered(feeds[0], Extent, SpanKeys(graph, feeds[1]), descending: false)));

    private MPSGraphTensor SpanKeys(MPSGraph graph, MPSGraphTensor keys) {
        MPSGraphTensor place = graph.Channel(keys, 1);
        MPSGraphTensor member = graph.Minimum(place, graph.Scalar(1d), name: null);
        MPSGraphTensor previous = graph.Slice(graph.Pad(member, MPSGraphPaddingMode.Constant, [0, 0, 1, 0], [0, 0, 0, 0], 0d, name: null), 2, 0, Extent.Width, name: null);
        MPSGraphTensor starts = graph.Scalar(1d) - member * previous * (graph.Scalar(2d) - graph.Maximum(place, graph.Scalar(1d), name: null));
        MPSGraphTensor span = graph.Cast(graph.CumulativeSum(starts, 2, exclusive: false, reverse: false, name: null), MPSDataType.Int64, name: null);
        MPSGraphTensor phase = graph.Cast(graph.Channel(keys, 2), MPSDataType.Int64, name: null);
        MPSGraphTensor group = span + span + phase;
        return group * graph.Constant(1L << 32, MPSDataType.Int64) + graph.FloatOrder(graph.Channel(keys, 0));
    }
}

internal sealed record AverageRanks(PixelExtent Extent) : GraphPass(Extent) {
    internal override long Operations => 1L << 4;

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor colors = graph.Reshape(graph.Colors(feeds[0]), [count, 3], name: null);
        MPSGraphTensor lanes = graph.Transpose(graph.ConcatTensors([colors, graph.ReductionSum(colors, 1, name: null) / graph.Scalar(3d)], 1, name: null), 0, 1, name: null);
        MPSGraphTensor order = graph.ArgSort(lanes, 1, descending: false, name: null);
        MPSGraphTensor sorted = graph.GatherAlongAxis(1, lanes, order, name: null);
        MPSGraphTensor position = graph.Cast(graph.CoordinateAlongAxis(1, [4, count], name: null), MPSDataType.Int32, name: null);
        MPSGraphTensor before = graph.Slice(graph.Pad(sorted, MPSGraphPaddingMode.Constant, [0, 1], [0, 0], double.NegativeInfinity, name: null), 1, 0, count, name: null);
        MPSGraphTensor after = graph.Slice(graph.Pad(sorted, MPSGraphPaddingMode.Constant, [0, 0], [0, 1], double.PositiveInfinity, name: null), 1, 1, count, name: null);
        MPSGraphTensor first = graph.CumulativeMaximum(graph.Select(graph.NotEqualTo(sorted, before, name: null), position, graph.Int(0), name: null),
            1, exclusive: false, reverse: false, name: null);
        MPSGraphTensor last = graph.CumulativeMinimum(graph.Select(graph.NotEqualTo(sorted, after, name: null), position, graph.Int(count - 1), name: null),
            1, exclusive: false, reverse: true, name: null);
        MPSGraphTensor rank = first + last + graph.Int(1);
        MPSGraphTensor tail = graph.Select(
            graph.LessThan(rank, graph.Int(count), name: null),
            graph.Negative(rank, name: null),
            graph.Int(2L * count) - rank, name: null);
        MPSGraphTensor probabilities = graph.Cast(tail, MPSDataType.Float32, name: null) / graph.Scalar(2d * count);
        MPSGraphTensor placed = graph.ScatterAlongAxis(1, probabilities, order, [4, count], MPSGraphScatterMode.Set, name: null);
        return [graph.Reshape(graph.Transpose(placed, 0, 1, name: null), Targets[0].Shape, name: null)];
    }
}

internal sealed record PrefixSum(PixelExtent Extent, int Axis, bool Exclusive) : GraphPass(Extent) {
    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) => [graph.CumulativeSum(feeds[0], Axis + 1, Exclusive, reverse: false, name: null)];
}

internal sealed record Quantiles(PixelExtent Extent, PixelExtent Strip, int Lower, int Upper) : GraphPass([new(Extent), new(Strip)], [new(Strip)]) {
    internal override long Operations => 1L << 4;

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor level = graph.Plane(feeds[0], 0, count);
        MPSGraphTensor valid = graph.GreaterThan(graph.Plane(feeds[0], 3, count), graph.Scalar(0d), name: null);
        MPSGraphTensor total = graph.Covered(valid);
        MPSGraphTensor ranks = graph.Plane(feeds[1], 0, Strip.Width);
        MPSGraphTensor ascending = graph.RankIndex(total, ranks, nearestRank: true);
        MPSGraphTensor picked = (Lower, Upper) switch {
            (_, 0) => Pick(Lower, descending: false),
            (0, _) => Pick(Upper, descending: true),
            _ => graph.Select(graph.GreaterThanOrEqualTo(ranks, graph.Scalar(0.5d), name: null), Pick(Upper, descending: true), Pick(Lower, descending: false), name: null),
        };
        MPSGraphTensor held = graph.Select(graph.GreaterThan(total, graph.Int(0), name: null), picked, graph.Scalar(0d), name: null);
        MPSGraphTensor values = graph.Reshape(held, [Strip.Width, 1], name: null);
        MPSGraphTensor coverage = graph.Broadcast(graph.Reshape(graph.Cast(total, MPSDataType.Float32, name: null), [1, 1], name: null), [Strip.Width, 1], name: null);
        return [graph.Reshape(graph.ConcatTensors([values, values, values, coverage], 1, name: null), Targets[0].Shape, name: null)];

        MPSGraphTensor Pick(int size, bool descending) {
            MPSGraphTensor covered = graph.Select(valid, level, graph.Scalar(descending ? double.NegativeInfinity : double.PositiveInfinity), name: null);
            MPSGraphTensor candidates = (size, descending) switch {
                (0, _) => covered,
                (_, true) => graph.TopK(covered, 0, (nuint)size, name: null)[0],
                _ => graph.BottomK(covered, 0, (nuint)size, name: null)[0],
            };
            MPSGraphTensor index = descending ? graph.Maximum(total - graph.Int(1) - ascending, graph.Int(0), name: null) : ascending;
            return graph.Pick(graph.Sort(candidates, 0, descending, name: null), size is 0 ? index : graph.Minimum(index, graph.Int(size - 1), name: null));
        }
    }
}

internal sealed record LevelPicks(PixelExtent Extent, int Count)
    : GraphPass([new(Extent)], [new(PixelExtent.Validated(Count, 1).ThrowIfFail())]) {
    internal override long Operations => 1L << 4;

    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        int count = Extent.Width * Extent.Height;
        MPSGraphTensor lights = graph.Reshape(graph.Colors(feeds[0]), [count, 3], name: null);
        MPSGraphTensor valid = graph.GreaterThan(graph.Plane(feeds[0], 3, count), graph.Scalar(0d), name: null);
        MPSGraphTensor level = graph.Select(valid, graph.Reshape(graph.ReductionMaximum(lights, [1], name: null), [count], name: null), graph.Scalar(double.PositiveInfinity), name: null);
        MPSGraphTensor shares = graph.Values([.. Enumerable.Range(0, Count).Select(pick => (pick + 0.5f) / Count)], MPSDataType.Float32);
        MPSGraphTensor index = graph.RankIndex(graph.Covered(valid), shares, nearestRank: false);
        MPSGraphTensor place = graph.Pick(graph.ArgSort(level, 0, descending: false, name: null), index);
        MPSGraphTensor colors = graph.Pick(lights, place);
        return [graph.Reshape(graph.ConcatTensors([colors, graph.Constant(1d, [Count, 1], MPSDataType.Float32)], 1, name: null), Targets[0].Shape, name: null)];
    }
}

internal sealed record OccupiedMeans(int Count) : GraphPass(PixelExtent.Validated(Count, 1).ThrowIfFail()) {
    internal override Seq<MPSGraphTensor> Build(MPSGraph graph, Seq<MPSGraphTensor> feeds) {
        MPSGraphTensor means = graph.Reshape(graph.Colors(feeds[0]), [Count, 3], name: null);
        MPSGraphTensor share = graph.Reshape(graph.Channel(feeds[0], 3), [Count, 1], name: null);
        MPSGraphTensor largest = graph.Pick(means, graph.Reshape(graph.ReductionArgMaximum(share, 0, name: null), [1], name: null));
        MPSGraphTensor entries = graph.Select(graph.Broadcast(graph.GreaterThan(share, graph.Scalar(0d), name: null), [Count, 3], name: null), means, graph.Broadcast(largest, [Count, 3], name: null), name: null);
        return [graph.Reshape(graph.ConcatTensors([entries, graph.Constant(1d, [Count, 1], MPSDataType.Float32)], 1, name: null), Targets[0].Shape, name: null)];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Sorting {
    internal static IO<Unit> Sorted(CommandScope scope, SortOrder order, MPSImage input, MPSImage destination)
        => input.Colored.Bind(extent => order switch {
            SortOrder.Spans spans => Spanned(scope, spans, extent, input, destination),
            SortOrder.Keyed keyed => Rows(scope, extent, input, input, destination, Some((keyed.Channel, keyed.Descending))),
        });

    private static IO<Unit> Spanned(CommandScope scope, SortOrder.Spans spans, PixelExtent extent, MPSImage input, MPSImage destination) {
        (float down, float across) = float.SinCos((float)spans.Heading.Radians);
        Parameters record = Parameters.Of(new Spans_parameters {
            metric = spans.Metric.Map(hue: Sort_metric.hue, saturation: Sort_metric.saturation, luma: Sort_metric.luma), style = spans.Style.Parameters(), luminance = spans.Working.Luminance,
            low = spans.Low, high = spans.High, jitter = spans.Jitter, length = (uint)spans.Length, raggedness = spans.Raggedness, angle = (float)spans.Heading.Radians,
            seed = new metal_seed_parameters { seed = spans.Seed },
        });
        return (from table in IO.lift(float.Abs(down) > float.Abs(across) ? PixelExtent.Validated(extent.Height, extent.Width) : extent)
                from keys in scope.Scratch(table)
                from _ in scope.Dispatch(record.Called("imaging_sort_keys"), keys, [input])
                from sorted in scope.Scratch(table)
                from __ in Rows(scope, table, keys, keys, sorted)
                from moves in scope.Scratch(extent)
                from ___ in scope.Dispatch(record.Called("imaging_sort_moves"), moves, [sorted])
                from placed in scope.Dispatch(Parameters.Of(new metal_varying_parameters { value = spans.Share, least = 1f }).Called("imaging_sorted"), destination, [input, moves])
                select placed).Bracket();
    }

    private static IO<Unit> Rows(CommandScope scope, PixelExtent extent, MPSImage pixels, MPSImage keys, MPSImage destination, Option<(int Index, bool Descending)> channel = default) {
        int count = int.Max(2, (int)BitOperations.RoundUpToPowerOf2((uint)extent.Width));
        int levels = BitOperations.Log2((uint)count);
        nuint storage = (nuint)(count * Unsafe.SizeOf<ulong>());
        return storage <= scope.Renderer.Device.MaxThreadgroupMemoryLength
            ? scope.Dispatch(Parameters.Of(channel.Map(static key => key.Descending ? -1 - key.Index : 1 + key.Index).IfNone(0)).Called("imaging_sort_rows") with {
                Collective = Some(ThreadgroupShape.AtMost(count / 2)),
                Block = (extent.Width, 1),
                ThreadgroupMemory = Some(storage),
                WorkUnits = (long)count * levels * (levels + 1) / 4,
            }, destination, [pixels, keys])
            : scope.Execute(new RowSort(extent, channel), channel.IsSome ? [pixels] : [pixels, keys], [destination]);
    }

    internal static IO<Unit> Ranked(CommandScope scope, Seq<float> ranks, PixelExtent extent, MPSImage levels, MPSImage destination)
        => (from strip in IO.lift(PixelExtent.Validated(ranks.Count, 1).Bind(TexturePool.Bounded))
            from validated in IO.lift(Fault.Unless(ranks.ForAll(static rank => rank is >= 0f and <= 1f), ImagingReason.Range, ranks))
            from held in IO.lift(PixelTable.Row([.. ranks.Map(static rank => new Vector4(rank, 0f, 0f, 0f))])).Bind(scope.Table)
            let tails = Tails((long)extent.Width * extent.Height, ranks)
            from ranked in scope.Execute(new Quantiles(extent, strip, tails.Lower, tails.Upper), [levels, held], [destination])
            select ranked).Bracket();

    internal static IO<Unit> Accumulate(CommandScope scope, ImageFilter.CumulativeSum sum, PixelExtent extent, MPSImage source, MPSImage destination)
        => IO.lift(Fault.Unless(sum.Axis is 0 or 1, ImagingReason.Range, sum.Axis))
            .Bind(_ => scope.Execute(new PrefixSum(extent, sum.Axis, sum.Exclusive), [source], [destination]));

    internal static IO<Unit> Score(CommandScope scope, ImageFilter.NormalScores scores, PixelExtent extent, MPSImage source, MPSImage destination)
        => (from ranks in scope.Scratch(extent)
            from ranked in scope.Execute(new AverageRanks(extent), [source], [ranks])
            from mapped in scope.Dispatch(Parameters.NoArguments.Called("imaging_normal_scores"), destination, [ranks])
            select mapped).Bracket();

    private static (int Lower, int Upper) Tails(long count, Seq<float> ranks) {
        const long Deepest = 1L << 10;
        (long shallow, long deep) = (Depth(ranks.Filter(static rank => rank < 0.5f)), Depth(ranks.Filter(static rank => rank >= 0.5f).Map(static rank => 1f - rank)));
        return long.Max(shallow, deep) <= long.Min(Deepest, count) ? ((int)shallow, (int)deep) : (0, 0);

        long Depth(Seq<float> shares) => (long)BitOperations.RoundUpToPowerOf2((ulong)shares.Map(share => (long)double.Ceiling(count * (double)share) + 1L).Max(0L));
    }

    extension(MPSGraph graph) {
        internal MPSGraphTensor FloatOrder(MPSGraphTensor values) {
            MPSGraphTensor bits = graph.Cast(graph.ReinterpretCast(values, MPSDataType.Int32, name: null), MPSDataType.Int64, name: null);
            MPSGraphTensor lowest = graph.Constant(int.MinValue, MPSDataType.Int64);
            MPSGraphTensor ordered = graph.Select(graph.LessThan(bits, graph.Constant(0d, MPSDataType.Int64), name: null), lowest - bits, bits, name: null);
            return ordered - lowest;
        }

        internal MPSGraphTensor Reordered(MPSGraphTensor image, PixelExtent extent, MPSGraphTensor key, bool descending) {
            MPSGraphTensor columns = graph.Cast(graph.CoordinateAlongAxis(1, [1, extent.Width], name: null), MPSDataType.Int64, name: null);
            MPSGraphTensor primary = graph.Reshape(key, [extent.Height, extent.Width], name: null) * graph.Constant(extent.Width, MPSDataType.Int64);
            MPSGraphTensor stable = descending ? primary - columns : primary + columns;
            MPSGraphTensor order = graph.ArgSort(stable, 1, descending, name: null);
            return graph.Reshape(
                graph.GatherAlongAxis(1, graph.Reshape(image, [extent.Height, extent.Width, 4], name: null),
                    graph.Broadcast(graph.Reshape(order, [extent.Height, extent.Width, 1], name: null), [extent.Height, extent.Width, 4], name: null), name: null),
                [1, extent.Height, extent.Width, 4], name: null);
        }

        internal MPSGraphTensor Covered(MPSGraphTensor valid) => graph.ReductionSum(graph.Cast(valid, MPSDataType.Int32, name: null), 0, name: null);

        internal MPSGraphTensor RankIndex(MPSGraphTensor total, MPSGraphTensor ranks, bool nearestRank) {
            const int FractionBits = 23;
            const int ExponentBits = 8;
            const int Bias = (1 << (ExponentBits - 1)) - 1;
            const int LeadingBit = 1 << FractionBits;
            MPSGraphTensor bits = graph.ReinterpretCast(ranks, MPSDataType.Int32, name: null);
            MPSGraphTensor exponent = graph.BitwiseAnd(graph.BitwiseRightShift(bits, graph.Int(FractionBits), name: null), graph.Int((1 << ExponentBits) - 1), name: null);
            MPSGraphTensor significand = graph.BitwiseOr(graph.BitwiseAnd(bits, graph.Int(LeadingBit - 1), name: null), graph.Int(LeadingBit), name: null);
            MPSGraphTensor shift = graph.Minimum(graph.Int(Bias + FractionBits) - exponent, graph.Int(sizeof(long) * 8 - 1), name: null);
            MPSGraphTensor product = graph.Cast(total, MPSDataType.Int64, name: null) * graph.Cast(significand, MPSDataType.Int64, name: null);
            MPSGraphTensor numerator = nearestRank ? graph.Maximum(product - graph.Constant(1d, MPSDataType.Int64), graph.Constant(0d, MPSDataType.Int64), name: null) : product;
            MPSGraphTensor raw = graph.Cast(graph.BitwiseRightShift(numerator, graph.Cast(shift, MPSDataType.Int64, name: null), name: null), MPSDataType.Int32, name: null);
            return graph.Minimum(raw, graph.Maximum(total - graph.Int(1), graph.Int(0), name: null), name: null);
        }
    }
}
