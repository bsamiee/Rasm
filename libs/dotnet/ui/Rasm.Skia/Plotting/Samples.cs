using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using MathNet.Numerics.Statistics;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using SuperLinq;

namespace Rasm.Skia.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class Samples : IInterpolated<Samples>, IEquatable<Samples> {
    private const int Shift = 6;
    private const int Block = 1 << Shift;
    private readonly Lazy<bool[]> _finite;
    private readonly Lazy<double[]> _ordered;
    private readonly Lazy<Seq<(float[] Low, float[] High)>> _levels;
    private readonly Lazy<Reach> _reach;
    private readonly Lazy<int> _hash;

    public Samples(ReadOnlyMemory<float> values, Option<long> revision = default)
        : this(Canonicalized(values.ToArray()), revision) { }

    private Samples(ImmutableArray<float> canonical, Option<long> revision) {
        Items = canonical;
        Revision = revision;
        _finite = new(() => {
            bool[] finite = new bool[Items.Length];
            TensorPrimitives.IsFinite(Items.AsSpan(), finite);
            return finite;
        });
        _ordered = new(() => [.. Items.Where(float.IsFinite).Select(static value => (double)value).Order()]);
        _levels = new(() => toSeq(SuperEnumerable.Generate(Coarsened(Values, Values), static level => Coarsened(level.Low, level.High))
            .TakeWhile(static level => level.Low.Length > 1)).Strict());
        _reach = new(() => Reach.Of(Items.AsSpan()));
        _hash = new(() => {
            HashCode code = default;
            code.Add(Items.Length);
            code.AddBytes(MemoryMarshal.AsBytes(Items.AsSpan()));
            return code.ToHashCode();
        });
    }

    public static Samples Immutable(ImmutableArray<float> values, Option<long> revision = default)
        => new(canonical: values switch {
            { IsDefaultOrEmpty: true } => [],
            _ when values.Any(static value => BitConverter.SingleToInt32Bits(value) != BitConverter.SingleToInt32Bits(Canonical(value))) => Canonicalized([.. values]),
            _ => values,
        }, revision);

    public ReadOnlyMemory<float> Values => Items.AsMemory();

    public ImmutableArray<float> Items { get; }

    public Option<long> Revision { get; }

    public long ApproximateBytes => (long)Items.Length * sizeof(float) + 64L;

    public Reach Reach => _reach.Value;

    public Option<AxisRange> Extent => Reach.Range;

    internal AxisRange Indexed => new(0f, int.Max(1, Items.Length - 1));

    public bool Equals([NotNullWhen(true)] Samples? other)
        => other is not null && (Items == other.Items
            || (Items.Length == other.Items.Length
                && (!_hash.IsValueCreated || !other._hash.IsValueCreated || _hash.Value == other._hash.Value)
                && MemoryMarshal.AsBytes(Items.AsSpan()).SequenceEqual(MemoryMarshal.AsBytes(other.Items.AsSpan()))));

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is Samples other && Equals(other);

    public override int GetHashCode() => _hash.Value;

    public static bool operator ==(Samples? left, Samples? right) => Equals(left, right);

    public static bool operator !=(Samples? left, Samples? right) => !Equals(left, right);

    public Option<Samples> Toward(Samples to, float progress)
        => Some(to).Filter(other => !float.IsNaN(progress) && other.Items.Length == Items.Length).Map(other => {
            float[] blended = new float[Items.Length];
            TensorPrimitives.Lerp(Items.AsSpan(), other.Items.AsSpan(), progress, blended);
            return new Samples(Canonicalized(blended), None);
        });

    public float Distance(Samples to) {
        using SpanOwner<float> apart = SpanOwner<float>.Allocate(int.Min(Items.Length, to.Items.Length));
        TensorPrimitives.Subtract(to.Items.AsSpan()[..apart.Length], Items.AsSpan()[..apart.Length], apart.Span);
        return apart.Length switch {
            0 => 0f,
            _ => MathF.Abs(TensorPrimitives.MaxMagnitudeNumber(apart.Span)),
        };
    }

    internal static float Canonical(float value) => value switch { float.NaN => float.NaN, 0f => 0f, _ => value };

    internal Samples On(Option<Axis> axis)
        => axis.Filter(held => Extent.Exists(range => !float.IsFinite(held.Fraction(range.From)) || !float.IsFinite(held.Fraction(range.To)))).Map(held => {
            float[] placed = [.. Items];
            held.Fractions(placed);
            TensorPrimitives.MultiplyAdd(placed, 0f, Items.AsSpan(), placed);
            return new Samples(Canonicalized(placed), None);
        }).IfNone(this);

    internal double[] Ordered => _ordered.Value;

    internal Option<float> At(int index) => index switch { >= 0 when index < Items.Length => Items[index], _ => None };

    internal double Slot(AxisRange domain) => ((double)domain.To - domain.From) / int.Max(1, Items.Length - 1);

    internal float Across(AxisRange domain, int index) => Canonical((float)(domain.From + index * Slot(domain)));

    internal Reach Spanned(AxisRange domain, double slots)
        => Items.Length switch {
            0 => Reach.Empty,
            var count => Reach.Of((float)(domain.From - slots * Slot(domain)), (float)(domain.From + (count - 1 + slots) * Slot(domain))),
        };

    private double Position(AxisRange domain, float across) => ((double)across - domain.From) / Slot(domain);

    private Option<(int Index, Vector2 Value)> DatumAt(AxisRange domain, int index) => At(index).Filter(float.IsFinite).Map(value => (Index: index, Value: new Vector2(Across(domain, index), value)));

    internal Seq<(int Index, Vector2 Value)> Data(AxisRange domain) => toSeq(Range(0, Items.Length)).Choose(index => DatumAt(domain, index));

    internal Option<(int Index, Vector2 Value)> Nearest(AxisRange domain, float across)
        => DatumAt(domain, int.Clamp(int.CreateSaturating(Math.Round(Position(domain, across), MidpointRounding.ToEven)), 0, int.Max(0, Items.Length - 1)));

    internal Option<(int Index, Vector2 Value)> Settled(AxisRange domain, int start, int sign, int low, int high) {
        return high < low ? None : Seek(sign) || Seek(-sign);

        Option<(int Index, Vector2 Value)> Seek(int toward)
            => DatumAt(domain, toward > 0
                ? System.Array.IndexOf(_finite.Value, value: true, start, high - start + 1)
                : System.Array.LastIndexOf(_finite.Value, value: true, start, start - low + 1));
    }

    internal (int Low, int High) Covered(AxisRange domain, Option<AxisRange> visible)
        => visible.Map(window => {
            (double first, double last) = Positions(domain, float.BitDecrement(window.Low), float.BitIncrement(window.High));
            return (int.Clamp(int.CreateSaturating(double.Ceiling(first)), 0, Items.Length),
                int.Clamp(int.CreateSaturating(double.Floor(last)), -1, Items.Length - 1));
        }).IfNone((0, Items.Length - 1));

    internal (int Start, int End) Visible(PlotPlane plane, AxisRange domain) {
        Axis axis = plane.Ruler(PhysicalAxis.Horizontal);
        Span<float> shown = [0f, 1f];
        axis.Values(shown);
        (double first, double last) = Positions(domain, shown[0], shown[1]);
        int start = int.Clamp(int.CreateSaturating(Math.Floor(first) - 1d), 0, Items.Length);
        int end = int.Clamp(int.CreateSaturating(Math.Ceiling(last) + 2d), start, Items.Length);
        int from = start + Enumerable.Range(start, end - start).TakeWhile(index => !float.IsFinite(axis.Fraction(Across(domain, index)))).Count();
        int to = end - Enumerable.Range(0, end - from).TakeWhile(offset => !float.IsFinite(axis.Fraction(Across(domain, end - offset - 1)))).Count();
        return (from, to);
    }

    private (double First, double Last) Positions(AxisRange domain, float from, float to) {
        (double start, double end) = (Position(domain, from), Position(domain, to));
        return (double.Min(start, end), double.Max(start, end));
    }

    internal Seq<(int Start, int End)> Runs((int Start, int End) window) {
        int end = int.Clamp(window.End, 0, Items.Length);
        return Runs(_finite.Value, int.Clamp(window.Start, 0, end), end);
    }

    internal static Seq<(int Start, int End)> Runs(bool[] finite, int start, int end) {
        int Next(int from, bool wanted) => System.Array.IndexOf(finite, wanted, from, end - from) switch { < 0 => end, var at => at };
        (int Start, int End) Run(int from) {
            int begin = Next(from, wanted: true);
            return (begin, Next(begin, wanted: false));
        }

        return toSeq(SuperEnumerable.Generate(Run(start), run => Run(run.End)).TakeWhile(static run => run.Start < run.End)).Strict();
    }

    internal Seq<Vector2[]> Decimated(PlotPlane plane, AxisRange domain, float columns, Seq<(int Start, int End)> runs)
        => runs.Map(run => {
            int Column(int index) => int.CreateSaturating(float.Clamp(MathF.Floor(plane.Fraction(PhysicalAxis.Horizontal, Across(domain, index)) * columns), -1f, columns));
            (int first, int last) = (Column(run.Start), Column(run.End - 1));
            float[] edges = [.. Enumerable.Range(int.Min(first, last) + 1, int.Abs(last - first)).Select(column => column / columns)];
            plane.Dimension(PhysicalAxis.Horizontal).Iter(axis => axis.Values(edges));
            return plane.Fractions([.. edges.Select(edge => int.Clamp(int.CreateSaturating(Math.Ceiling(Position(domain, edge))), run.Start, run.End))
                .Append(run.Start).Append(run.End).Distinct().Order()
                .Window(2, cut => Kept(domain, cut[0], cut[1])).SelectMany(static kept => kept)]);
        }).Strict();

    private Vector2[] Kept(AxisRange domain, int start, int end) {
        Vector2 Sample(int index) => new(Across(domain, index), Items[index]);
        return (end - start) switch {
            <= 4 => [.. Enumerable.Range(start, end - start).Select(Sample)],
            <= Block => [.. Seq(start, start + TensorPrimitives.IndexOfMin(Items.AsSpan()[start..end]), start + TensorPrimitives.IndexOfMax(Items.AsSpan()[start..end]), end - 1)
                .Distinct().Order().Select(Sample)],
            _ => Envelope(),
        };

        Vector2[] Envelope() {
            Vector2 opening = Sample(start);
            Vector2 closing = Sample(end - 1);
            float middle = Across(domain, start + (end - start) / 2);
            (float low, float high) = Spread(start, end, _levels.Value.Count - 1);
            return opening.Y <= closing.Y ? [opening, new(middle, low), new(middle, high), closing] : [opening, new(middle, high), new(middle, low), closing];
        }
    }

    internal float Peak(int start, int end) => Spread(start, end, end - start > Block ? _levels.Value.Count - 1 : -1).High;

    private (float Low, float High) Spread(int start, int end, int level) {
        long size = 1L << (Shift * (level + 1));
        (int first, int last) = ((int)((start + size - 1L) / size), (int)(end / size));
        return (start < end, level, first < last) switch {
            (false, _, _) => (float.PositiveInfinity, float.NegativeInfinity),
            (_, < 0, _) => (TensorPrimitives.MinNumber(Items.AsSpan()[start..end]), TensorPrimitives.MaxNumber(Items.AsSpan()[start..end])),
            (_, _, false) => Spread(start, end, level - 1),
            _ => Joined(Joined(Spread(start, (int)(first * size), level - 1), Spread((int)(last * size), end, level - 1)),
                (TensorPrimitives.MinNumber(_levels.Value[level].Low.AsSpan(first..last)), TensorPrimitives.MaxNumber(_levels.Value[level].High.AsSpan(first..last)))),
        };
    }

    private static ImmutableArray<float> Canonicalized(float[] owned) {
        foreach (ref float value in owned.AsSpan())
            value = Canonical(value);

        return ImmutableCollectionsMarshal.AsImmutableArray(owned);
    }

    private static (float Low, float High) Joined((float Low, float High) one, (float Low, float High) other) => (float.MinNumber(one.Low, other.Low), float.MaxNumber(one.High, other.High));

    private static (float[] Low, float[] High) Coarsened(ReadOnlyMemory<float> low, ReadOnlyMemory<float> high) {
        (float[] lows, float[] highs) = (new float[((low.Length - 1) >> Shift) + 1], new float[((low.Length - 1) >> Shift) + 1]);
        ParallelHelper.For(0, lows.Length, new Coarsening(low, high, lows, highs), minimumActionsPerThread: 256);
        return (lows, highs);
    }

    private readonly struct Coarsening(ReadOnlyMemory<float> low, ReadOnlyMemory<float> high, float[] lows, float[] highs) : IAction {
        public void Invoke(int i) {
            (int start, int count) = (i << Shift, int.Min(Block, low.Length - (i << Shift)));
            lows[i] = TensorPrimitives.MinNumber(low.Span.Slice(start, count));
            highs[i] = TensorPrimitives.MaxNumber(high.Span.Slice(start, count));
        }
    }
}

public sealed record Reach {
    private readonly float _low;
    private readonly float _high;
    private readonly float _least;

    private Reach(float low, float high, float least) => (_low, _high, _least) = (Samples.Canonical(low), Samples.Canonical(high), Samples.Canonical(least));

    public static Reach Empty { get; } = new(float.PositiveInfinity, float.NegativeInfinity, float.PositiveInfinity);

    public Option<AxisRange> Range
        => (_high - _low) switch {
            float.PositiveInfinity => new AxisRange(-float.MaxValue / 2f, float.MaxValue / 2f),
            _ => AxisRange.Around(_low, _high),
        };

    public Option<AxisRange> Positive => AxisRange.Around(_least, _high);

    public AxisRange Rounded => ((Cuts(0.1f) is [var low, .., var high] ? AxisRange.Validated(low, high).ToOption() : None) || Range).IfNone(AxisRange.Unit);

    public static Reach Of(params ReadOnlySpan<float> values)
        => values.IsEmpty ? Empty : (TensorPrimitives.MinNumber(values), TensorPrimitives.MaxNumber(values)) switch {
            ( > 0f and var low, < float.PositiveInfinity and var high) => new(low, high, low),
            ( > float.NegativeInfinity and var low, <= 0f and var high) => new(low, high, float.PositiveInfinity),
            _ => Finite(values),
        };

    public Reach Joined(Reach other) => new(float.Min(_low, other._low), float.Max(_high, other._high), float.Min(_least, other._least));

    private (double From, double To) Interval
        => (_high - _low) switch {
            > 0f => (_low, _high),
            _ => Range.Map(static range => (range.From, range.To)).IfNone((float.NaN, float.NaN)),
        };

    public float Fraction(float value) {
        (double from, double to) = Interval;
        return (float)((value - from) / (to - from));
    }

    internal float[] Fractions(ReadOnlySpan<float> values) {
        (double from, double to) = Interval;
        float[] fractions = new float[values.Length];
        using SpanOwner<double> wide = SpanOwner<double>.Allocate(values.Length);
        TensorPrimitives.ConvertTruncating(values, wide.Span);
        TensorPrimitives.Subtract(wide.Span, from, wide.Span);
        TensorPrimitives.Divide(wide.Span, to - from, wide.Span);
        TensorPrimitives.ConvertTruncating(wide.Span, fractions);
        return fractions;
    }

    internal Seq<float> Cuts(float share)
        => (from range in Range
            from nice in Axis.Nice(float.Max(share * range.Span, float.Max(float.BitIncrement(range.Low) - range.Low, range.High - float.BitDecrement(range.High))))
            let first = Math.Floor(range.Low / nice.Step)
            let count = Math.Ceiling(range.High / nice.Step) - first
            where count is > 0d and < int.MaxValue
            select toSeq(Enumerable.Range(0, (int)count + 1)
                .Select(index => Samples.Canonical(float.CreateSaturating(double.Clamp((first + index) * nice.Step, -float.MaxValue, float.MaxValue)))).Distinct()).Strict()).IfNone([]);

    private static Reach Finite(ReadOnlySpan<float> values) {
        (float low, float high, float positive) = (float.PositiveInfinity, float.NegativeInfinity, float.PositiveInfinity);
        foreach (float value in values) {
            (low, high, positive) = value switch {
                > 0f and < float.PositiveInfinity => (float.Min(low, value), float.Max(high, value), float.Min(positive, value)),
                > float.NegativeInfinity and <= 0f => (float.Min(low, value), float.Max(high, value), positive),
                _ => (low, high, positive),
            };
        }

        return new(low, high, positive);
    }
}

[ComplexValueObject]
[ValidationError<Fault<SkiaReason>>]
public sealed partial class Summary : IInterpolated<Summary> {
    public float Minimum { get; }
    public float Lower { get; }
    public float Median { get; }
    public float Upper { get; }
    public float Maximum { get; }

    [MethodShape]
    public static Fin<Summary> Validated(float minimum, float lower, float median, float upper, float maximum)
        => TryCreate(minimum, lower, median, upper, maximum, out Summary? made, out Fault<SkiaReason>? fault) ? made : fault;

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float minimum, ref float lower, ref float median, ref float upper, ref float maximum) {
        (minimum, lower, median, upper, maximum) = (Samples.Canonical(minimum), Samples.Canonical(lower), Samples.Canonical(median), Samples.Canonical(upper), Samples.Canonical(maximum));
        validationError = float.IsFinite(minimum) && float.IsFinite(maximum)
            && minimum <= lower && lower <= median && median <= upper && upper <= maximum
            ? null : Fault.Of(SkiaReason.Order, (minimum, lower, median, upper, maximum));
    }

    public static Fin<Summary> Of(Samples samples)
        => Fault.Unless(samples.Ordered.Length > 0, SkiaReason.Missing, samples.Values.Length)
            .Map(_ => SortedArrayStatistics.FiveNumberSummary(samples.Ordered))
            .Bind(static five => Validated((float)five[0], (float)five[1], (float)five[2], (float)five[3], (float)five[4]));

    public Option<Summary> Toward(Summary to, float progress)
        => Validated(float.Lerp(Minimum, to.Minimum, progress), float.Lerp(Lower, to.Lower, progress), float.Lerp(Median, to.Median, progress),
            float.Lerp(Upper, to.Upper, progress), float.Lerp(Maximum, to.Maximum, progress)).ToOption();

    public float Distance(Summary to) => TensorPrimitives.Distance([Minimum, Lower, Median, Upper, Maximum], [to.Minimum, to.Lower, to.Median, to.Upper, to.Maximum]);
}
