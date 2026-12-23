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

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class Samples : IInterpolated<Samples>, IEquatable<Samples> {
    private readonly struct Coarsening(int length, (int Low, int High)[] blocks, Func<int, int, (int Low, int High)> reduce) : IAction {
        public void Invoke(int i) => blocks[i] = reduce(i << Shift, (int)long.Min(length, ((long)i + 1) << Shift));
    }

    private const int Shift = 6;
    private const int Block = 1 << Shift;
    private readonly Lazy<bool[]> _finite;
    private readonly Lazy<double[]> _ordered;
    private readonly Lazy<ImmutableArray<(int Low, int High)[]>> _levels;
    private readonly Lazy<(Reach Reach, int FiniteCount)> _reach;
    private readonly Lazy<int> _hash;

    public ImmutableArray<float> Items { get; }

    public Option<long> Revision { get; }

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
        _levels = new(() => [.. SuperEnumerable.Generate(Coarsened(Items.Length, Scan), level =>
            Coarsened(level.Length, (start, end) => Joined(level.AsSpan(start..end)))).TakeWhile(static level => level.Length > 1)]);
        _reach = new(() => Reach.Measured(Items.AsSpan()));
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

    internal static Samples Owned(float[] values) => new(Canonicalized(values), None);

    public ReadOnlyMemory<float> Values => Items.AsMemory();

    public long ApproximateBytes
        => 64L + (long)Items.Length * sizeof(float) + (_finite.IsValueCreated ? (long)_finite.Value.Length * sizeof(bool) : 0L)
            + (_ordered.IsValueCreated ? (long)_ordered.Value.Length * sizeof(double) : 0L)
            + (_levels.IsValueCreated ? _levels.Value.Sum(static level => (long)level.Length * 2 * sizeof(int)) : 0L);

    public Reach Reach => _reach.Value.Reach;

    internal int FiniteCount => _reach.Value.FiniteCount;

    public Option<AxisRange> Extent => Reach.Range;

    internal AxisRange Indexed => new(0f, int.Max(1, Items.Length - 1));

    internal double[] Ordered => _ordered.Value;

    public bool Equals([NotNullWhen(true)] Samples? other)
        => other is not null && (Items == other.Items
            || (Items.Length == other.Items.Length
                && (!_hash.IsValueCreated || !other._hash.IsValueCreated || _hash.Value == other._hash.Value)
                && MemoryMarshal.AsBytes(Items.AsSpan()).SequenceEqual(MemoryMarshal.AsBytes(other.Items.AsSpan()))));

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is Samples other && Equals(other);

    public override int GetHashCode() => _hash.Value;

    public static bool operator ==(Samples? left, Samples? right) => Equals(left, right);

    public static bool operator !=(Samples? left, Samples? right) => !Equals(left, right);

    internal static float Canonical(float value) => value switch { float.NaN => float.NaN, 0f => 0f, _ => value };

    private static ImmutableArray<float> Canonicalized(float[] owned) {
        foreach (ref float value in owned.AsSpan())
            value = Canonical(value);

        return ImmutableCollectionsMarshal.AsImmutableArray(owned);
    }

    // --- [INTERPOLATION]

    public Option<Samples> Toward(Samples to, float progress)
        => Some(to).Filter(other => !float.IsNaN(progress) && other.Items.Length == Items.Length).Map(other => {
            float[] blended = new float[Items.Length];
            TensorPrimitives.Lerp(Items.AsSpan(), other.Items.AsSpan(), progress, blended);
            return Owned(blended);
        });

    public float Distance(Samples to) {
        using SpanOwner<float> apart = SpanOwner<float>.Allocate(int.Min(Items.Length, to.Items.Length));
        TensorPrimitives.Subtract(to.Items.AsSpan()[..apart.Length], Items.AsSpan()[..apart.Length], apart.Span);
        return apart.Length switch {
            0 => 0f,
            _ => MathF.Abs(TensorPrimitives.MaxMagnitudeNumber(apart.Span)),
        };
    }

    // --- [POSITIONS]

    internal Samples On(Option<Axis> axis)
        => axis.Filter(held => Extent.Exists(range => !float.IsFinite(held.Fraction(range.From)) || !float.IsFinite(held.Fraction(range.To)))).Map(held => {
            float[] placed = [.. Items];
            held.Fractions(placed);
            TensorPrimitives.MultiplyAdd(placed, 0f, Items.AsSpan(), placed);
            return Owned(placed);
        }).IfNone(this);

    internal Option<float> At(int index) => index switch { >= 0 when index < Items.Length => Items[index], _ => None };

    internal double Slot(AxisRange domain) => ((double)domain.To - domain.From) / int.Max(1, Items.Length - 1);

    internal float Across(AxisRange domain, int index) => Canonical((float)(domain.From + index * Slot(domain)));

    internal Reach Spanned(AxisRange domain, double slots)
        => Items.Length switch {
            0 => Reach.Empty,
            var count => Reach.Of((float)(domain.From - slots * Slot(domain)), (float)(domain.From + (count - 1 + slots) * Slot(domain))),
        };

    private double Position(AxisRange domain, float across) => ((double)across - domain.From) / Slot(domain);

    private (double First, double Last) Positions(AxisRange domain, float from, float to) {
        (double start, double end) = (Position(domain, from), Position(domain, to));
        return (double.Min(start, end), double.Max(start, end));
    }

    private Vector2 PointAt(AxisRange domain, int index) => new(Across(domain, index), Items[index]);

    private Option<(int Index, Vector2 Value)> DatumAt(AxisRange domain, int index)
        => At(index).Filter(float.IsFinite).Map(_ => (Index: index, Value: PointAt(domain, index)));

    internal Seq<(int Index, Vector2 Value)> Data(AxisRange domain) => toSeq(Range(0, Items.Length)).Choose(index => DatumAt(domain, index));

    internal int IndexAt(AxisRange domain, float across)
        => int.Clamp(int.CreateSaturating(Math.Round(Position(domain, across), MidpointRounding.ToEven)), 0, int.Max(0, Items.Length - 1));

    // --- [QUERIES]

    internal Option<(int Index, Vector2 Value)> Nearest(AxisRange domain, float across, Axis display, float limit, Func<Vector2, bool> admitted) {
        (int first, int last) = Covered(domain, display.Domain);
        float origin = display.Fraction(across);
        if (first > last || !float.IsFinite(origin)) return None;
        int at = (int)Math.Floor(double.Clamp(Position(domain, across), first, last));
        (int left, int right) = (Previous(at), Next(at + 1));
        (float before, float after) = (Distance(left), Distance(right));
        while (float.Min(before, after) is < float.PositiveInfinity and var distance && distance <= limit) {
            bool previous = before < after || (before == after && int.IsEvenInteger(left));
            int index = previous ? left : right;
            Vector2 value = PointAt(domain, index);
            if (admitted(value)) return Some((index, value));
            if (previous) {
                left = Previous(left - 1);
                before = Distance(left);
            } else {
                right = Next(right + 1);
                after = Distance(right);
            }
        }

        return None;

        int Previous(int start) => start < first ? -1 : System.Array.LastIndexOf(_finite.Value, value: true, start, start - first + 1);

        int Next(int start) => start > last ? -1 : System.Array.IndexOf(_finite.Value, value: true, start, last - start + 1);

        float Distance(int index) => index < first || index > last ? float.PositiveInfinity
            : float.MinNumber(float.PositiveInfinity, float.Abs(display.Fraction(Across(domain, index)) - origin));
    }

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

    // --- [DECIMATION]

    internal Seq<Vector2[]> Decimated(PlotPlane plane, AxisRange domain, float columns, Seq<(int Start, int End)> runs)
        => runs.Map(run => {
            Axis axis = plane.Ruler(PhysicalAxis.Horizontal);
            Span<float> shares = [Across(domain, run.Start), Across(domain, run.End - 1)];
            axis.Fractions(shares);
            double Column(float share) => double.Clamp(Math.Floor((double)share * columns), -1d, columns);
            (double first, double last) = (Column(shares[0]), Column(shares[1]));
            int length = run.End - run.Start;
            int inner = int.CreateSaturating(double.Abs(last - first));
            if (inner >= length - 1) return plane.Fractions([.. Enumerable.Range(run.Start, length).Select(index => PointAt(domain, index))]);

            using SpanOwner<float> edgeOwner = SpanOwner<float>.Allocate(inner);
            Span<float> edges = edgeOwner.Span;
            for (int index = 0; index < inner; index++) edges[index] = (float)((first <= last ? first + 1d + index : first - index) / columns);
            if (!edges.IsEmpty) axis.Values(edges);
            using SpanOwner<Vector2> keptOwner = SpanOwner<Vector2>.Allocate((int)long.Min(length, 4L * (inner + 1)));
            Span<Vector2> kept = keptOwner.Span;
            (int start, int written) = (run.Start, 0);
            for (int cell = 0; cell <= inner; cell++) {
                int end = cell < inner ? int.Clamp(int.CreateSaturating(Math.Ceiling(Position(domain, edges[cell]))), start, run.End) : run.End;
                int count = end - start;
                if (count is <= 4) {
                    for (int at = start; at < end; at++) kept[written++] = PointAt(domain, at);
                } else {
                    (int low, int high) = Spread(start, end);
                    (int one, int two) = (int.Min(low, high), int.Max(low, high));
                    kept[written++] = PointAt(domain, start);
                    if (one > start) kept[written++] = PointAt(domain, one);
                    if (two > int.Max(start, one)) kept[written++] = PointAt(domain, two);
                    if (end - 1 > two) kept[written++] = PointAt(domain, end - 1);
                }

                start = end;
            }

            return plane.Fractions(kept[..written].ToArray());
        }).Strict();

    internal Option<(int Index, float Value)> PeakAt(int start, int end, bool minimum) {
        (int low, int high) = Spread(start, end);
        int index = minimum ? low : high;
        return index >= 0 ? Some((index, Items[index])) : None;
    }

    private (int Low, int High) Spread(int start, int end)
        => Spread(start, end, end - start > Block ? _levels.Value.Length - 1 : -1);

    private (int Low, int High) Spread(int start, int end, int level) {
        long size = 1L << (Shift * (level + 1));
        (int first, int last) = ((int)((start + size - 1L) / size), (int)(end / size));
        return (start < end, level, first < last) switch {
            (false, _, _) => (-1, -1),
            (_, < 0, _) => Scan(start, end),
            (_, _, false) => Spread(start, end, level - 1),
            _ => Joined(Joined(Spread(start, (int)(first * size), level - 1), Spread((int)(last * size), end, level - 1)),
                Joined(_levels.Value[level].AsSpan(first..last))),
        };
    }

    private (int Low, int High) Scan(int start, int end) {
        ReadOnlySpan<float> values = Items.AsSpan()[start..end];
        if (TensorPrimitives.IsFiniteAll(values)) return (start + TensorPrimitives.IndexOfMin(values), start + TensorPrimitives.IndexOfMax(values));
        (int Low, int High) extremes = (-1, -1);
        for (int at = start; at < end; at++)
            if (float.IsFinite(Items[at])) extremes = Joined(extremes, (at, at));

        return extremes;
    }

    private (int Low, int High) Joined((int Low, int High) one, (int Low, int High) other) {
        int Pick(int left, int right, bool minimum) => (left, right) switch {
            ( < 0, _) => right,
            (_, < 0) => left,
            _ => Items[left].CompareTo(Items[right]) switch {
                0 => int.Min(left, right),
                < 0 => minimum ? left : right,
                _ => minimum ? right : left,
            },
        };
        return (Pick(one.Low, other.Low, minimum: true), Pick(one.High, other.High, minimum: false));
    }

    private (int Low, int High) Joined(ReadOnlySpan<(int Low, int High)> blocks) {
        (int Low, int High) extremes = (-1, -1);
        foreach ((int Low, int High) block in blocks) extremes = Joined(extremes, block);
        return extremes;
    }

    private static (int Low, int High)[] Coarsened(int length, Func<int, int, (int Low, int High)> reduce) {
        (int Low, int High)[] blocks = new (int, int)[((length - 1) >> Shift) + 1];
        ParallelHelper.For(0, blocks.Length, new Coarsening(length, blocks, reduce), minimumActionsPerThread: 256);
        return blocks;
    }
}

public sealed record Reach {
    private readonly float _least;

    public static Reach Empty { get; } = new(float.PositiveInfinity, float.NegativeInfinity, float.PositiveInfinity);

    internal float Low { get; }
    internal float High { get; }

    private Reach(float low, float high, float least) => (Low, High, _least) = (Samples.Canonical(low), Samples.Canonical(high), Samples.Canonical(least));

    public static Reach Of(params ReadOnlySpan<float> values) => Measured(values).Reach;

    public Option<AxisRange> Range
        => (High - Low) switch {
            float.PositiveInfinity => new AxisRange(-float.MaxValue / 2f, float.MaxValue / 2f),
            _ => AxisRange.Around(Low, High),
        };

    public Option<AxisRange> Positive => AxisRange.Around(_least, High);

    public AxisRange Rounded => ((Cuts(0.1f) is [var low, .., var high] ? AxisRange.Validated(low, high).ToOption() : None) || Range).IfNone(AxisRange.Unit);

    private (double From, double To) Interval
        => (High - Low) switch {
            > 0f => (Low, High),
            _ => Range.Map(static range => (range.From, range.To)).IfNone((float.NaN, float.NaN)),
        };

    internal static (Reach Reach, int FiniteCount) Measured(ReadOnlySpan<float> values)
        => values.IsEmpty ? (Empty, 0)
            : (TensorPrimitives.MinNumber(values), TensorPrimitives.MaxNumber(values)) switch {
                ( > 0f and var low, < float.PositiveInfinity and var high) when TensorPrimitives.IsFiniteAll(values) => (new(low, high, low), values.Length),
                ( > float.NegativeInfinity and var low, <= 0f and var high) when TensorPrimitives.IsFiniteAll(values) => (new(low, high, float.PositiveInfinity), values.Length),
                _ => Finite(values),
            };

    public Reach Joined(Reach other) => new(float.Min(Low, other.Low), float.Max(High, other.High), float.Min(_least, other._least));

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
            let far = float.Abs(float.MaxMagnitude(range.Low, range.High))
            from nice in Axis.Nice(double.Max((double)share * range.Span, far - float.BitDecrement(far)))
            let first = Math.Floor(range.Low / nice.Step)
            let count = Math.Ceiling(range.High / nice.Step) - first
            where count is > 0d and < int.MaxValue
            select toSeq(Enumerable.Range(0, (int)count + 1)
                .Select(index => Samples.Canonical(float.CreateSaturating(double.Clamp((first + index) * nice.Step, -float.MaxValue, float.MaxValue)))).Distinct()).Strict()).IfNone([]);

    private static (Reach Reach, int FiniteCount) Finite(ReadOnlySpan<float> values) {
        (float low, float high, float positive, int count) = (float.PositiveInfinity, float.NegativeInfinity, float.PositiveInfinity, 0);
        foreach (float value in values) {
            (low, high, positive, count) = value switch {
                > 0f and < float.PositiveInfinity => (float.Min(low, value), float.Max(high, value), float.Min(positive, value), count + 1),
                > float.NegativeInfinity and <= 0f => (float.Min(low, value), float.Max(high, value), positive, count + 1),
                _ => (low, high, positive, count),
            };
        }

        return (new(low, high, positive), count);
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

    public static Fin<Summary> Of(Samples samples)
        => Fault.Unless(samples.FiniteCount > 0, SkiaReason.Missing, samples.Values.Length)
            .Map(_ => SortedArrayStatistics.FiveNumberSummary(samples.Ordered))
            .Bind(static five => Validated((float)five[0], (float)five[1], (float)five[2], (float)five[3], (float)five[4]));

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float minimum, ref float lower, ref float median, ref float upper, ref float maximum) {
        (minimum, lower, median, upper, maximum) = (Samples.Canonical(minimum), Samples.Canonical(lower), Samples.Canonical(median), Samples.Canonical(upper), Samples.Canonical(maximum));
        validationError = float.IsFinite(minimum) && float.IsFinite(maximum)
            && minimum <= lower && lower <= median && median <= upper && upper <= maximum
            ? null : Fault.Of(SkiaReason.Order, (minimum, lower, median, upper, maximum));
    }

    public Option<Summary> Toward(Summary to, float progress)
        => Validated(float.Lerp(Minimum, to.Minimum, progress), float.Lerp(Lower, to.Lower, progress), float.Lerp(Median, to.Median, progress),
            float.Lerp(Upper, to.Upper, progress), float.Lerp(Maximum, to.Maximum, progress)).ToOption();

    public float Distance(Summary to) => TensorPrimitives.Distance([Minimum, Lower, Median, Upper, Maximum], [to.Minimum, to.Lower, to.Median, to.Upper, to.Maximum]);
}
