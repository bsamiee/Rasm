using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using MathNet.Numerics.Statistics;
using Rasm.UI.Motion;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class Samples : IInterpolated<Samples> {
    private const int Shift = 6;
    private const int Block = 1 << Shift;

    private readonly Lazy<bool[]> _finite;
    private readonly Lazy<Seq<(float[] Low, float[] High)>> _levels;
    private readonly Lazy<Option<AxisRange>> _extent;

    public Samples(ReadOnlyMemory<float> values) {
        Values = values;
        _finite = new(() => {
            bool[] finite = new bool[values.Length];
            TensorPrimitives.IsFinite(values.Span, finite);
            return finite;
        });
        _levels = new(() => toSeq(SuperEnumerable.Generate(Coarsened(values, values), static level => Coarsened(level.Low, level.High)).TakeWhile(static level => level.Low.Length > 1)).Strict());
        _extent = new(() => Runs((0, values.Length)).Map(run => Spread(run.Start, run.End, _levels.Value.Count - 1)).Fold((Low: float.PositiveInfinity, High: float.NegativeInfinity), Joined) switch {
            var (low, high) => AxisRange.Validated(low, high).ToOption(),
        });
    }

    public ReadOnlyMemory<float> Values { get; }

    public Option<AxisRange> Extent => _extent.Value;

    public Option<Samples> Toward(Samples to, float progress)
        => Some(to).Filter(other => other.Values.Length == Values.Length).Map(other => {
            float[] blended = new float[Values.Length];
            TensorPrimitives.Lerp(Values.Span, other.Values.Span, progress, blended);
            return new Samples(blended);
        });

    internal double[] Finite => [.. MemoryMarshal.ToEnumerable(Values).Where(float.IsFinite).Select(static value => (double)value)];

    internal Option<float> At(int index) => (uint)index < (uint)Values.Length ? Some(Values.Span[index]) : None;

    internal float Slot(AxisRange domain) => Values.Length > 1 ? domain.Span / (Values.Length - 1) : domain.Span;

    internal float Across(AxisRange domain, int index) => domain.From + (index * Slot(domain));

    private float Position(AxisRange domain, float across) => (across - domain.From) / Slot(domain);

    private Option<Datum> DatumAt(AxisRange domain, int index) => At(index).Filter(float.IsFinite).Map(value => new Datum(index, new Vector2(Across(domain, index), value)));

    internal Seq<Datum> Data(AxisRange domain) => toSeq(Range(0, Values.Length)).Choose(index => DatumAt(domain, index));

    internal Option<Datum> Nearest(AxisRange domain, float across)
        => DatumAt(domain, int.Clamp(int.CreateSaturating(MathF.Round(Position(domain, across), MidpointRounding.ToEven)), 0, int.Max(0, Values.Length - 1)));

    internal Option<Datum> Settled(AxisRange domain, int target, int sign) {
        Option<Datum> after = DatumAt(domain, System.Array.IndexOf(_finite.Value, value: true, target));
        Option<Datum> before = DatumAt(domain, System.Array.LastIndexOf(_finite.Value, value: true, target));
        return sign > 0 ? after | before : before | after;
    }

    internal (int Start, int End) Visible(PlotPlane plane, AxisRange domain) {
        (float first, float last) = (Position(domain, plane.Value(PhysicalAxis.Horizontal, 0f)), Position(domain, plane.Value(PhysicalAxis.Horizontal, 1f)));
        int start = int.Clamp(int.CreateSaturating(MathF.Floor(float.Min(first, last)) - 1f), 0, Values.Length);
        return (start, int.Clamp(int.CreateSaturating(MathF.Ceiling(float.Max(first, last)) + 2f), start, Values.Length));
    }

    internal int Shown(PlotPlane plane, AxisRange domain)
        => int.Clamp(int.CreateSaturating(MathF.Abs(Position(domain, plane.Value(PhysicalAxis.Horizontal, 1f)) - Position(domain, plane.Value(PhysicalAxis.Horizontal, 0f)))), 0, Values.Length);

    internal Seq<(int Start, int End)> Runs((int Start, int End) window) {
        int end = int.Min(window.End, Values.Length);
        int Next(int from, bool finite) => System.Array.IndexOf(_finite.Value, finite, from, end - from) switch { < 0 => end, var at => at };
        (int Start, int End) Run(int from) => Next(from, finite: true) switch { var start => (start, Next(start, finite: false)) };
        return toSeq(SuperEnumerable.Generate(Run(int.Min(window.Start, end)), run => Run(run.End)).TakeWhile(static run => run.Start < run.End)).Strict();
    }

    internal Seq<Vector2[]> Decimated(PlotPlane plane, AxisRange domain, float columns, Seq<(int Start, int End)> runs)
        => runs.Map(run => {
            int Column(int index) => int.CreateSaturating(float.Clamp(MathF.Floor(plane.Fraction(PhysicalAxis.Horizontal, Across(domain, index)) * columns), -1f, columns));
            (int first, int last) = (Column(run.Start), Column(run.End - 1));
            float[] edges = [.. Enumerable.Range(int.Min(first, last) + 1, int.Abs(last - first)).Select(column => column / columns)];
            plane.Dimension(PhysicalAxis.Horizontal).Iter(axis => axis.Values(edges));
            return plane.Fractions([.. edges.Select(edge => int.Clamp(int.CreateSaturating(MathF.Ceiling(Position(domain, edge))), run.Start, run.End))
                .Append(run.Start).Append(run.End).Distinct().Order()
                .Window(2, cut => Kept(domain, cut[0], cut[1])).SelectMany(static kept => kept)]);
        }).Strict();

    private Vector2[] Kept(AxisRange domain, int start, int end) {
        Vector2 Sample(int index) => new(Across(domain, index), Values.Span[index]);
        (Vector2 opening, Vector2 closing, float middle) = (Sample(start), Sample(end - 1), Across(domain, start + ((end - start) / 2)));
        return (end - start) switch {
            <= 4 => [.. Enumerable.Range(start, end - start).Select(Sample)],
            <= Block => [.. Seq(start, start + TensorPrimitives.IndexOfMin(Values.Span[start..end]), start + TensorPrimitives.IndexOfMax(Values.Span[start..end]), end - 1).Distinct().Order().Select(Sample)],
            _ => Spread(start, end, _levels.Value.Count - 1) switch {
                var (low, high) => opening.Y <= closing.Y ? [opening, new(middle, low), new(middle, high), closing] : [opening, new(middle, high), new(middle, low), closing],
            },
        };
    }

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

    private static (float[] Low, float[] High) Coarsened(ReadOnlyMemory<float> low, ReadOnlyMemory<float> high) {
        (float[] lows, float[] highs) = (new float[((low.Length - 1) >> Shift) + 1], new float[((low.Length - 1) >> Shift) + 1]);
        Parallel.For(0, lows.Length, block => {
            (int start, int count) = (block << Shift, int.Min(Block, low.Length - (block << Shift)));
            lows[block] = TensorPrimitives.MinNumber(low.Span.Slice(start, count));
            highs[block] = TensorPrimitives.MaxNumber(high.Span.Slice(start, count));
        });
        return (lows, highs);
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
