using System.Runtime.InteropServices;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Reach {
    private const float Tenth = 0.1f;

    private readonly float _low;
    private readonly float _high;
    private readonly float _least;

    private Reach(float low, float high, float least) => (_low, _high, _least) = (low, high, least);

    public static Reach Empty { get; } = new(float.PositiveInfinity, float.NegativeInfinity, float.PositiveInfinity);

    public Option<AxisRange> Range
        => (_high - _low) switch {
            float.PositiveInfinity => Some(new AxisRange(-float.MaxValue / 2f, float.MaxValue / 2f)),
            _ => AxisRange.Around(_low, _high),
        };

    public Option<AxisRange> Positive => AxisRange.Around(_least, _high);

    public AxisRange Rounded => ((Cuts(Tenth) is [var low, .., var high] ? AxisRange.Validated(low, high).ToOption() : None) || Range).IfNone(AxisRange.Unit);

    public static Reach Of(params ReadOnlySpan<float> values) => new Samples(values.ToArray()).Reach;

    public Reach Joined(Reach other) => new(float.Min(_low, other._low), float.Max(_high, other._high), float.Min(_least, other._least));

    internal Seq<float> Cuts(float share)
        => (from range in Range
            from nice in Axis.Nice(share * range.Span)
            let first = Math.Floor(MathF.BitIncrement(range.Low) / nice.Step)
            let count = (int)(Math.Ceiling(MathF.BitDecrement(range.High) / nice.Step) - first)
            select toSeq(Enumerable.Range(0, count + 1).Select(index => (float)((first + index) * nice.Step)).ToArray())).IfNone([]);

    internal static Reach Of((float Low, float High) spread, ReadOnlyMemory<float> values)
        => new(spread.Low, spread.High, spread.Low > 0f ? spread.Low : MemoryMarshal.ToEnumerable(values).Where(static value => value is > 0f and < float.PositiveInfinity).DefaultIfEmpty(float.PositiveInfinity).Min());
}
