using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance.Helpers;
using MathNet.Numerics.Statistics;
using Rasm.UI.Motion;
using RBush;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class Samples : IInterpolated<Samples> {
    private const int Shift = 6;
    private const int SegmentsPerThread = 256;

    private readonly Lazy<(int[] Starts, int[] Ends)> _runs;
    private readonly Lazy<Seq<(float[] Low, float[] High)>> _levels;
    private readonly Lazy<Option<AxisRange>> _extent;

    public Samples(ReadOnlyMemory<float> values) {
        Values = values;
        _runs = new(() => Split(values));
        _levels = new(() => toSeq(SuperEnumerable.Generate(Coarsening.Of(values, values), static level => Coarsening.Of(level.Low, level.High)).TakeWhile(static level => level.Low.Length > 1)).Strict());
        _extent = new(() => Runs((0, values.Length)).Fold((Low: float.PositiveInfinity, High: float.NegativeInfinity), (held, run) => Joined(held, Spread(run.Start, run.End))) switch {
            var (low, high) => AxisRange.Validated(low, high).ToOption(),
        });
    }

    // --- [VALUES]

    public ReadOnlyMemory<float> Values { get; }

    public Option<AxisRange> Extent => _extent.Value;

    public Option<Samples> Toward(Samples to, float progress)
        => Some(to).Filter(other => other.Values.Length == Values.Length).Map(other => {
            float[] blended = new float[Values.Length];
            TensorPrimitives.Lerp(Values.Span, other.Values.Span, progress, blended);
            return new Samples(blended);
        });

    internal double[] Finite {
        get {
            double[] widened = new double[Values.Length];
            TensorPrimitives.ConvertTruncating(Values.Span, widened);
            return System.Array.FindAll(widened, double.IsFinite);
        }
    }

    internal Option<float> At(int index) => (uint)index < (uint)Values.Length ? Some(Values.Span[index]) : None;

    // --- [DOMAIN]

    internal float Slot(AxisRange domain) => Values.Length > 1 ? domain.Span / (Values.Length - 1) : domain.Span;

    internal float Across(AxisRange domain, int index) => domain.From + (index * Slot(domain));

    private Option<Datum> DatumAt(AxisRange domain, int index) => At(index).Filter(float.IsFinite).Map(value => new Datum(index, new Vector2(Across(domain, index), value)));

    internal Seq<Datum> Data(AxisRange domain) => toSeq(Range(0, Values.Length)).Choose(index => DatumAt(domain, index));

    internal Option<Datum> Nearest(AxisRange domain, float across)
        => DatumAt(domain, int.Clamp(int.CreateSaturating(MathF.Round(Position(domain, across), MidpointRounding.ToEven)), 0, int.Max(0, Values.Length - 1)));

    internal (int Start, int End) Visible(PlotPlane plane, AxisRange domain, (float Low, float High) window) {
        (float first, float last) = (Position(domain, plane.Value(PhysicalAxis.Horizontal, window.Low)), Position(domain, plane.Value(PhysicalAxis.Horizontal, window.High)));
        int start = int.Clamp(int.CreateSaturating(MathF.Floor(float.Min(first, last)) - 1f), 0, Values.Length);
        return (start, int.Clamp(int.CreateSaturating(MathF.Ceiling(float.Max(first, last)) + 2f), start, Values.Length));
    }

    internal int Shown(PlotPlane plane, AxisRange domain)
        => int.Clamp(int.CreateSaturating(MathF.Abs(Position(domain, plane.Value(PhysicalAxis.Horizontal, 1f)) - Position(domain, plane.Value(PhysicalAxis.Horizontal, 0f)))), 0, Values.Length);

    internal Option<Datum> Settled(AxisRange domain, int target, int sign) {
        (int[] starts, int[] ends) = _runs.Value;
        Option<int> after = Bound(ends, target + 1) switch { var run when run < ends.Length => int.Max(starts[run], target), _ => None };
        Option<int> before = (Bound(starts, target + 1) - 1) switch { >= 0 and var run => int.Min(ends[run] - 1, target), _ => None };
        return (sign > 0 ? after | before : before | after).Bind(index => DatumAt(domain, index));
    }

    private float Position(AxisRange domain, float across) => (across - domain.From) / Slot(domain);

    // --- [RUNS]

    internal Seq<(int Start, int End)> Runs((int Start, int End) window) {
        (int[] starts, int[] ends) = _runs.Value;
        int first = Bound(ends, window.Start + 1);
        return toSeq(Enumerable.Range(first, int.Max(0, Bound(starts, window.End) - first)).Select(index => (Start: int.Max(starts[index], window.Start), End: int.Min(ends[index], window.End))))
            .Filter(static run => run.Start < run.End);
    }

    private static int Bound(int[] ascending, int value) => System.Array.BinarySearch(ascending, value) switch { < 0 and var missed => ~missed, var found => found };

    private static (int[] Starts, int[] Ends) Split(ReadOnlyMemory<float> values)
        => (values.IsEmpty, !values.IsEmpty && TensorPrimitives.IsFiniteAll(values.Span)) switch {
            (true, _) => ([], []),
            (_, true) => ([0], [values.Length]),
            _ => Split(Finites(values.Span)),
        };

    private static (int[] Starts, int[] Ends) Split(bool[] finite) {
        int Next(int from, bool held) => System.Array.IndexOf(finite, held, from) switch { < 0 => finite.Length, var at => at };
        (int Start, int End) Run(int from) => Next(from, held: true) switch { var start => (start, Next(start, held: false)) };
        (int Start, int End)[] runs = [.. SuperEnumerable.Generate(Run(0), run => Run(run.End)).TakeWhile(static run => run.Start < run.End)];
        return (System.Array.ConvertAll(runs, static run => run.Start), System.Array.ConvertAll(runs, static run => run.End));
    }

    private static bool[] Finites(ReadOnlySpan<float> values) {
        bool[] finite = new bool[values.Length];
        TensorPrimitives.IsFinite(values, finite);
        return finite;
    }

    // --- [DECIMATION]

    internal Seq<Vector2[]> Decimated(PlotPlane plane, AxisRange domain, float columns, Seq<(int Start, int End)> runs)
        => runs.Map(run => {
            int Column(int index) => int.CreateSaturating(float.Clamp(MathF.Floor(plane.Fraction(PhysicalAxis.Horizontal, Across(domain, index)) * columns), -1f, columns));
            (int first, int last) = (Column(run.Start), Column(run.End - 1));
            return run.End - run.Start <= 4L * (int.Abs(last - first) + 1)
                ? Whole(plane, domain, run)
                : Folded(plane, domain, Cuts(plane, domain, columns, run, (first, last)));
        }).Strict();

    private Vector2[] Whole(PlotPlane plane, AxisRange domain, (int Start, int End) run) {
        float[] across = new float[run.End - run.Start];
        TensorPrimitives.ConvertTruncating<int, float>(Enumerable.Range(run.Start, across.Length).ToArray(), across);
        TensorPrimitives.Multiply(across, Slot(domain), across);
        TensorPrimitives.Add(across, domain.From, across);
        return plane.Fractions(across, Values[run.Start..run.End].ToArray());
    }

    private int[] Cuts(PlotPlane plane, AxisRange domain, float columns, (int Start, int End) run, (int First, int Last) columned) {
        int direction = int.Sign(columned.Last - columned.First);
        float[] edges = [.. Enumerable.Range(0, int.Abs(columned.Last - columned.First)).Select(step => (columned.First + int.Max(direction, 0) + (direction * step)) / columns)];
        int[] cuts = new int[edges.Length];
        plane.Values(PhysicalAxis.Horizontal, edges);
        TensorPrimitives.Subtract(edges, domain.From, edges);
        TensorPrimitives.Divide(edges, Slot(domain), edges);
        TensorPrimitives.Ceiling(edges, edges);
        TensorPrimitives.ConvertSaturating<float, int>(edges, cuts);
        TensorPrimitives.Clamp(cuts, run.Start, run.End, cuts);
        return [run.Start, .. cuts, run.End];
    }

    private Vector2[] Folded(PlotPlane plane, AxisRange domain, int[] cuts) {
        Folding folding = new(this, domain, cuts);
        ParallelHelper.For(0, cuts.Length - 1, folding, SegmentsPerThread);
        return plane.Fractions(folding.Across, folding.Up);
    }

    private (float Low, float High) Spread(int start, int end) => Spread(start, end, _levels.Value.Count - 1);

    private (float Low, float High) Spread(int start, int end, int level) {
        long size = 1L << (Shift * (level + 1));
        (int first, int last) = ((int)((start + size - 1L) / size), (int)(end / size));
        return (start < end, level, first < last) switch {
            (false, _, _) => (float.PositiveInfinity, float.NegativeInfinity),
            (_, < 0, _) => (TensorPrimitives.MinNumber(Values.Span[start..end]), TensorPrimitives.MaxNumber(Values.Span[start..end])),
            (_, _, false) => Spread(start, end, level - 1),
            _ => Joined(Joined(Spread(start, (int)(first * size), level - 1), Spread((int)(last * size), end, level - 1)),
                (TensorPrimitives.MinNumber(_levels.Value[level].Low.AsSpan(first..last)), TensorPrimitives.MaxNumber(_levels.Value[level].High.AsSpan(first..last)))),
        };
    }

    private static (float Low, float High) Joined((float Low, float High) one, (float Low, float High) other) => (float.MinNumber(one.Low, other.Low), float.MaxNumber(one.High, other.High));

    private readonly struct Folding(Samples samples, AxisRange domain, int[] cuts) : IAction {
        private const int Corners = 4;

        internal float[] Across { get; } = new float[Corners * (cuts.Length - 1)];
        internal float[] Up { get; } = new float[Corners * (cuts.Length - 1)];

        public void Invoke(int i) {
            int first = int.Min(cuts[i], cuts[^1] - 1);
            int last = int.Max(first, cuts[i + 1] - 1);
            (float low, float high) = samples.Spread(first, last + 1);
            (float opening, float closing) = (samples.Values.Span[first], samples.Values.Span[last]);
            float middle = samples.Across(domain, first + ((last - first) / 2));
            ReadOnlySpan<float> across = [samples.Across(domain, first), middle, middle, samples.Across(domain, last)];
            ReadOnlySpan<float> up = [opening, opening <= closing ? low : high, opening <= closing ? high : low, closing];
            across.CopyTo(Across.AsSpan(Corners * i));
            up.CopyTo(Up.AsSpan(Corners * i));
        }
    }

    private readonly struct Coarsening(ReadOnlyMemory<float> low, ReadOnlyMemory<float> high) : IAction {
        private const int BlocksPerThread = 1 << 10;

        private float[] Low { get; } = new float[Blocks(low)];
        private float[] High { get; } = new float[Blocks(low)];

        public void Invoke(int i) {
            System.Range block = (i << Shift)..(int)long.Min(low.Length, (i + 1L) << Shift);
            Low[i] = TensorPrimitives.MinNumber(low.Span[block]);
            High[i] = TensorPrimitives.MaxNumber(high.Span[block]);
        }

        internal static (float[] Low, float[] High) Of(ReadOnlyMemory<float> low, ReadOnlyMemory<float> high) {
            Coarsening coarsening = new(low, high);
            ParallelHelper.For(0, coarsening.Low.Length, coarsening, BlocksPerThread);
            return (coarsening.Low, coarsening.High);
        }

        private static int Blocks(ReadOnlyMemory<float> values) => (int)((values.Length + (1L << Shift) - 1L) >> Shift);
    }
}

public readonly record struct Datum(int Index, Vector2 Value);

public sealed record Nearest(Seq<Key> Plot, HashMap<Key, Datum> Data);

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class Summary : IInterpolated<Summary> {
    public float Minimum { get; }
    public float Lower { get; }
    public float Median { get; }
    public float Upper { get; }
    public float Maximum { get; }

    public static Fin<Summary> Validated(float minimum, float firstQuartile, float median, float thirdQuartile, float maximum)
        => Fault.Unless(float.IsFinite(minimum) && float.IsFinite(maximum) && minimum <= firstQuartile && firstQuartile <= median && median <= thirdQuartile && thirdQuartile <= maximum, UIReason.Order, (minimum, firstQuartile, median, thirdQuartile, maximum))
            .Map(_ => new Summary(minimum, firstQuartile, median, thirdQuartile, maximum));

    public static Fin<Summary> Of(Samples samples)
        => samples.Finite switch {
            var finite => Fault.Unless(finite.Length > 0, UIReason.Missing, nameof(samples)).Map(_ => ArrayStatistics.FiveNumberSummaryInplace(finite) switch {
                var five => new Summary((float)five[0], (float)five[1], (float)five[2], (float)five[3], (float)five[4]),
            }),
        };

    public Option<Summary> Toward(Summary to, float progress)
        => Validated(float.Lerp(Minimum, to.Minimum, progress), float.Lerp(Lower, to.Lower, progress), float.Lerp(Median, to.Median, progress), float.Lerp(Upper, to.Upper, progress), float.Lerp(Maximum, to.Maximum, progress)).ToOption();
}

internal sealed class Indexed(int index, Vector2 at) : ISpatialData {
    private static readonly Seq<float> s_reaches = toSeq(SuperEnumerable.Generate(1f, static reach => 4f * reach).TakeWhile(static reach => reach < 1e12f)).Strict();

    private readonly Envelope _envelope = new(at.X, at.Y, at.X, at.Y);

    private int Index { get; } = index;

    public ref readonly Envelope Envelope => ref _envelope;

    internal static RBush<Indexed> Tree(Seq<Vector2> at) {
        RBush<Indexed> tree = new();
        tree.BulkLoad(at.Map(static (held, index) => new Indexed(index, held)).Filter(static held => float.IsFinite((float)held._envelope.MinX) && float.IsFinite((float)held._envelope.MinY)));
        return tree;
    }

    internal static Option<int> Nearest(RBush<Indexed> tree, PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, Func<int, float> distance) {
        Option<(int Index, float Distance)> Within(float reach)
            => Boxed(frame, local, along, reach).Bind(box => toSeq(tree.Search(in box)).Map(held => (held.Index, Distance: distance(held.Index))).Filter(static held => float.IsFinite(held.Distance))
                .Fold(Option<(int Index, float Distance)>.None, static (best, held) => best.Filter(kept => kept.Distance <= held.Distance) | Some(held)));
        return (from found in s_reaches.AsEnumerable().Select(Within).FirstOrDefault(static held => held.IsSome)
                from nearest in Within(found.Distance)
                select nearest.Index);
    }

    private static Option<Envelope> Boxed(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach) {
        Vector2 offset = along.Match(Some: axis => axis.With(Vector2.Zero, reach), None: () => new Vector2(reach));
        (double Low, double High) Bound(PhysicalAxis dimension, float one, float two)
            => along.Exists(axis => axis.Cross == dimension) ? (double.NegativeInfinity, double.PositiveInfinity) : (float.Min(one, two), float.Max(one, two));
        return from low in frame.Valued(local - (SKPoint)offset)
               from high in frame.Valued(local + (SKPoint)offset)
               select (Bound(PhysicalAxis.Horizontal, low.X, high.X), Bound(PhysicalAxis.Vertical, low.Y, high.Y)) switch {
                   var (across, up) => new Envelope(across.Low, up.Low, across.High, up.High),
               };
    }
}
