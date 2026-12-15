using Rasm.UI.Editing.Values;
using Rasm.UI.Mounting;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true, ConstructorAccessModifier = AccessModifier.Internal)]
public sealed partial class AxisRange : IInterpolated<AxisRange> {
    public static AxisRange Unit { get; } = new(0f, 1f);

    public float From { get; }
    public float To { get; }

    internal static Seq<Lens<AxisRange, float>> Ends { get; } = [
        Lens<AxisRange, float>.New(static range => range.From, static from => range => Validated(from, range.To).IfFail(range)),
        Lens<AxisRange, float>.New(static range => range.To, static to => range => Validated(range.From, to).IfFail(range)),
    ];

    public float Span => To - From;
    public float Mid => (float)(((double)From + To) / 2d);
    public float Low => float.Min(From, To);
    public float High => float.Max(From, To);

    public bool Contains(float value) => value >= Low && value <= High;

    public static Option<AxisRange> Around(float low, float high)
        => Centered(low, high, low switch {
            0f => 0.5f,
            _ => MathF.Max(MathF.Abs(low) / 2f, float.Epsilon),
        });

    private static Option<AxisRange> Centered(float low, float high, float half)
        => (low.CompareTo(high) switch {
            0 => Validated(MathF.Max(-float.MaxValue, low - half), MathF.Min(float.MaxValue, low + half)),
            _ => Validated(low, high),
        }).ToOption();

    public Option<AxisRange> Scaled(float from, float to, float factor)
        => Factor.Validated(factor).ToOption().Bind(scale => Validated((float)(to + ((double)From - from) * (float)scale), (float)(to + ((double)To - from) * (float)scale)).ToOption());

    public Option<AxisRange> Shifted(float delta) => Validated(From + delta, To + delta).ToOption();

    public static Fin<AxisRange> Validated(float from, float to)
        => Fault.Unless(float.IsFinite(from) && float.IsFinite(to) && float.IsFinite(to - from) && from.CompareTo(to) is not 0, UIReason.Range, (from, to)).Map(_ => new AxisRange(from, to));

    public Option<AxisRange> Toward(AxisRange to, float progress) => Validated(float.Lerp(From, to.From, progress), float.Lerp(To, to.To, progress)).ToOption();

    public float Distance(AxisRange to) => float.Hypot(to.From - From, to.To - To);
}

public readonly record struct Tick(float Value, bool Major);
