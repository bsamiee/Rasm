using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Layout;
using SuperLinq;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct DataPoint(int Index, Vector2 Value) {
    [Description("The value that colors it")]
    public Option<float> Intensity { get; init; }
}

[Description("A column of values, with NaN where one is missing")]
public sealed class Samples : IInterpolated<Samples>, IEquatable<Samples> {
    private const int Shift = 6;
    private readonly Lazy<ImmutableArray<float>> _items;
    private readonly Option<(AxisRange Domain, Func<float, float> Read)> _source;
    private readonly Lazy<bool[]> _finite;
    private readonly Lazy<(int Low, int High)[]> _blocks;
    private readonly Lazy<(DataExtent Extent, int FiniteCount)> _extent;
    private readonly Lazy<int> _hash;

    public ImmutableArray<float> Items => _items.Value;

    [Description("The function the values are read from, where there is one")]
    public Option<Func<float, float>> Function => _source.Map(static source => source.Read);

    public Samples(ReadOnlyMemory<float> values) : this(Canonicalized(values.ToArray()), None) { }

    internal Samples(AxisRange domain, Func<float, float> read)
        : this(new(() => Canonicalized(Generate.LinearSpacedMap(256, 0d, 1d, share => read((float)double.Lerp(domain.From, domain.To, share))).Value)), Some((domain, read))) { }

    private Samples(Lazy<ImmutableArray<float>> items, Option<(AxisRange Domain, Func<float, float> Read)> source) {
        (_items, _source) = (items, source);
        _finite = new(() => {
            bool[] finite = new bool[Items.Length];
            TensorPrimitives.IsFinite(Items.AsSpan(), finite);
            return finite;
        });
        _blocks = new(() => [.. Enumerable.Range(0, (Items.Length + (1 << Shift) - 1) >> Shift)
            .Select(block => Scan(block << Shift, int.Min(Items.Length, (block + 1) << Shift)))]);
        _extent = new(() => DataExtent.Measured(Items.AsSpan()));
        _hash = new(() => {
            HashCode code = default;
            code.Add(_source);
            if (_source.IsNone) code.AddBytes(MemoryMarshal.AsBytes(Items.AsSpan()));
            return code.ToHashCode();
        });
    }

    [Description("A column of any numbers, such as one value of each record")]
    public static Samples Of<T>(IEnumerable<T> values) where T : INumberBase<T> => Owned([.. values.Select(static value => float.CreateSaturating(value))]);

    [Description("One level for every row")]
    public static implicit operator Samples(float level) => Owned([level]);

    private static Samples Owned(float[] values) => new(Canonicalized(values), None);

    public DataExtent Extent => _extent.Value.Extent;

    public int FiniteCount => _extent.Value.FiniteCount;

    internal AxisRange Indexed => new(0f, int.Max(1, Items.Length - 1));

    public bool Equals([NotNullWhen(true)] Samples? other)
        => other is not null && _source == other._source && (_source.IsSome || Items == other.Items
            || (Items.Length == other.Items.Length
                && (!_hash.IsValueCreated || !other._hash.IsValueCreated || _hash.Value == other._hash.Value)
                && MemoryMarshal.AsBytes(Items.AsSpan()).SequenceEqual(MemoryMarshal.AsBytes(other.Items.AsSpan()))));

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is Samples other && Equals(other);

    public override int GetHashCode() => _hash.Value;

    public static bool operator ==(Samples? left, Samples? right) => Equals(left, right);

    public static bool operator !=(Samples? left, Samples? right) => !Equals(left, right);

    internal static float Canonical(float value) => value switch { float.NaN => float.NaN, 0f => 0f, _ => value };

    private static Lazy<ImmutableArray<float>> Canonicalized(float[] owned) {
        foreach (ref float value in owned.AsSpan())
            value = Canonical(value);

        return new(ImmutableCollectionsMarshal.AsImmutableArray(owned));
    }

    // --- [INTERPOLATION]

    public Option<Samples> Toward(Samples to, float progress) {
        return (from start in _source
                from end in to._source
                from domain in start.Domain.Toward(end.Domain, progress)
                select new Samples(domain, at => {
                    double share = ((double)at - domain.From) / ((double)domain.To - domain.From);
                    return float.Lerp(Shared(start, share), Shared(end, share), progress);
                })) || Some(to).Filter(other => !float.IsNaN(progress) && other.Items.Length == Items.Length).Map(other => {
                    float[] blended = new float[Items.Length];
                    TensorPrimitives.Lerp(Items.AsSpan(), other.Items.AsSpan(), progress, blended);
                    return Owned(blended);
                });

        static float Shared((AxisRange Domain, Func<float, float> Read) source, double share) => source.Read((float)double.Lerp(source.Domain.From, source.Domain.To, share));
    }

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
        => axis.Filter(held => Extent.Range.Exists(range => !float.IsFinite(held.Fraction(range.From)) || !float.IsFinite(held.Fraction(range.To)))).Map(held => {
            float[] placed = [.. Items];
            held.Fractions(placed);
            TensorPrimitives.MultiplyAdd(placed, 0f, Items.AsSpan(), placed);
            return Owned(placed);
        }).IfNone(this);

    internal Option<float> At(int index) => index switch { >= 0 when index < Items.Length => Items[index], >= 0 when Items.Length is 1 => Items[0], _ => None };

    public double Spacing(AxisRange domain) => ((double)domain.To - domain.From) / int.Max(1, Items.Length - 1);

    internal float Across(AxisRange domain, int index) => Canonical((float)(domain.From + index * Spacing(domain)));

    internal DataExtent Spanned(AxisRange domain, double slots)
        => Items.Length switch {
            0 => DataExtent.Empty,
            var count => DataExtent.Of((float)(domain.From - slots * Spacing(domain)), (float)(domain.From + (count - 1 + slots) * Spacing(domain))),
        };

    private double Position(AxisRange domain, float across) => ((double)across - domain.From) / Spacing(domain);

    private (double First, double Last) Positions(AxisRange domain, float from, float to) {
        (double start, double end) = (Position(domain, from), Position(domain, to));
        return (double.Min(start, end), double.Max(start, end));
    }

    private Vector2 PointAt(AxisRange domain, int index) => new(Across(domain, index), Items[index]);

    private Option<DataPoint> DatumAt(AxisRange domain, int index)
        => At(index).Filter(float.IsFinite).Map(_ => new DataPoint(index, PointAt(domain, index)));

    internal Seq<DataPoint> Data(AxisRange domain) => toSeq(Range(0, Items.Length)).Choose(index => DatumAt(domain, index));

    internal int IndexAt(AxisRange domain, float across)
        => int.Clamp(int.CreateSaturating(Math.Round(Position(domain, across), MidpointRounding.ToEven)), 0, int.Max(0, Items.Length - 1));

    // --- [QUERIES]

    internal Option<DataPoint> Nearest(AxisRange domain, float across, Axis display, float limit, Func<Vector2, bool> admitted) {
        (int first, int last) = Covered(domain, display.Domain);
        float origin = display.Fraction(across);
        if (first > last || !float.IsFinite(origin)) return None;
        int at = (int)Math.Floor(double.Clamp(Position(domain, across), first, last));
        Option<(float Apart, DataPoint Datum)> before = Sought(at, -1, limit);
        return toSeq((before.ToSeq() + Sought(at + 1, 1, before.Map(static found => found.Apart).IfNone(limit)).ToSeq())
            .OrderBy(static found => found.Apart).ThenBy(static found => int.IsOddInteger(found.Datum.Index))).Head.Map(static found => found.Datum);

        Option<(float Apart, DataPoint Datum)> Sought(int start, int step, float most) {
            for (int index = start; index >= first && index <= last; index += step) {
                if (!_finite.Value[index]) continue;
                Vector2 value = PointAt(domain, index);
                float apart = float.Abs(display.Fraction(value.X) - origin);
                if (!(apart <= most)) return None;
                if (admitted(value)) return Some((apart, new DataPoint(index, value)));
            }

            return None;
        }
    }

    internal Option<DataPoint> Settled(AxisRange domain, int start, int sign, int low, int high) {
        return high < low ? None : Seek(sign) || Seek(-sign);

        Option<DataPoint> Seek(int toward)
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
            int inner = int.CreateSaturating(double.Abs(last - first));
            if (inner >= run.End - run.Start - 1) return plane.Fractions([.. Enumerable.Range(run.Start, run.End - run.Start).Select(index => PointAt(domain, index))]);

            float[] edges = [.. Enumerable.Range(0, inner).Select(index => (float)((first <= last ? first + 1d + index : first - index) / columns))];
            axis.Values(edges);
            List<Vector2> kept = [with(int.Min(run.End - run.Start, 4 * (inner + 1)))];
            (int start, int taken) = (run.Start, run.Start - 1);
            for (int cell = 0; cell <= inner && start < run.End; cell++) {
                int end = cell < inner ? int.Clamp(int.CreateSaturating(Math.Ceiling(Position(domain, edges[cell]))), start, run.End) : run.End;
                (int low, int high) = Spread(start, end);
                foreach (int at in (ReadOnlySpan<int>)[start, int.Min(low, high), int.Max(low, high), end - 1]) {
                    if (at <= taken) continue;
                    kept.Add(PointAt(domain, at));
                    taken = at;
                }

                start = end;
            }

            return plane.Fractions([.. kept]);
        }).Strict();

    internal Option<(int Index, float Value)> PeakAt(int start, int end, bool minimum) {
        (int low, int high) = Spread(start, end);
        int index = minimum ? low : high;
        return index >= 0 ? Some((index, Items[index])) : None;
    }

    private (int Low, int High) Spread(int start, int end) {
        (int first, int last) = ((start + (1 << Shift) - 1) >> Shift, end >> Shift);
        if (first >= last) return Scan(start, end);
        (int Low, int High) extremes = Joined(Scan(start, first << Shift), Scan(last << Shift, end));
        foreach ((int Low, int High) block in _blocks.Value.AsSpan(first..last)) extremes = Joined(extremes, block);
        return extremes;
    }

    private (int Low, int High) Scan(int start, int end) {
        if (start >= end) return (-1, -1);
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
}

public sealed record DataExtent {
    private readonly float _least;

    public static DataExtent Empty { get; } = new(float.PositiveInfinity, float.NegativeInfinity, float.PositiveInfinity);

    public float Low { get; }
    public float High { get; }

    private DataExtent(float low, float high, float least) => (Low, High, _least) = (Samples.Canonical(low), Samples.Canonical(high), Samples.Canonical(least));

    public static DataExtent Of(params ReadOnlySpan<float> values) => Measured(values).Extent;

    public Option<AxisRange> Range
        => (High - Low) switch {
            float.PositiveInfinity => new AxisRange(-float.MaxValue / 2f, float.MaxValue / 2f),
            _ => AxisRange.Around(Low, High),
        };

    public Option<AxisRange> Positive => AxisRange.Around(_least, High);

    internal static (DataExtent Extent, int FiniteCount) Measured(ReadOnlySpan<float> values) {
        (float low, float high, float least, int count) = (float.PositiveInfinity, float.NegativeInfinity, float.PositiveInfinity, 0);
        foreach (float value in values) {
            if (!float.IsFinite(value)) continue;
            (low, high, least, count) = (float.Min(low, value), float.Max(high, value), value > 0f ? float.Min(least, value) : least, count + 1);
        }

        return (new(low, high, least), count);
    }

    public DataExtent Joined(DataExtent other) => new(float.Min(Low, other.Low), float.Max(High, other.High), float.Min(_least, other._least));

    public Seq<float> Breaks(float share)
        => (from range in Range
            let far = float.Abs(float.MaxMagnitude(range.Low, range.High))
            from nice in ScaleTicks.Nice(double.Max((double)share * range.Span, far - float.BitDecrement(far)))
            let first = Math.Floor(range.Low / nice.Step)
            let count = Math.Ceiling(range.High / nice.Step) - first
            where count is > 0d and < int.MaxValue
            select toSeq(Enumerable.Range(0, (int)count + 1)
                .Select(index => Samples.Canonical(float.CreateSaturating(double.Clamp((first + index) * nice.Step, -float.MaxValue, float.MaxValue)))).Distinct()).Strict()).IfNone([]);
}
