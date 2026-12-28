using System.Numerics;
using MetalPerformanceShaders;
using MetalPerformanceShadersGraph;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Quantiles(PixelExtent Extent, PixelExtent Strip, int Lower, int Upper) : GraphPass([new(Extent), new(Strip)], [new(Strip)]) {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Sorting {
    internal static IO<Unit> Ranked(CommandScope scope, Seq<float> ranks, PixelExtent extent, MPSImage levels, MPSImage destination)
        => (from strip in IO.lift(PixelExtent.Validated(ranks.Count, 1).Bind(TexturePool.Bounded))
            from validated in IO.lift(Fault.Unless(ranks.ForAll(static rank => rank is >= 0f and <= 1f), ImagingReason.Range, ranks))
            from held in IO.lift(PixelTable.Row([.. ranks.Map(static rank => new Vector4(rank, 0f, 0f, 0f))])).Bind(scope.Table)
            let tails = Tails((long)extent.Width * extent.Height, ranks)
            from ranked in scope.Execute(new Quantiles(extent, strip, tails.Lower, tails.Upper), [levels, held], [destination])
            select ranked).Bracket();

    private static (int Lower, int Upper) Tails(long count, Seq<float> ranks) {
        const long Deepest = 1L << 10;
        (long shallow, long deep) = (Depth(ranks.Filter(static rank => rank < 0.5f)), Depth(ranks.Filter(static rank => rank >= 0.5f).Map(static rank => 1f - rank)));
        return long.Max(shallow, deep) <= long.Min(Deepest, count) ? ((int)shallow, (int)deep) : (0, 0);

        long Depth(Seq<float> shares) => (long)BitOperations.RoundUpToPowerOf2((ulong)shares.Map(share => (long)double.Ceiling(count * (double)share) + 1L).Max(0L));
    }

    extension(MPSGraph graph) {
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
