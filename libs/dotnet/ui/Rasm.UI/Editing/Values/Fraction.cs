using Rasm.UI.Mounting;

namespace Rasm.UI.Editing.Values;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<float>(SkipFactoryMethods = true, ConstructorAccessModifier = AccessModifier.Internal, AllowDefaultStructs = true, DefaultInstancePropertyName = nameof(MinValue))]
public readonly partial struct Fraction : IInterpolated<Fraction> {
    public static Fraction Half { get; } = new(0.5f);
    public static Fraction MaxValue { get; } = new(1f);

    public Fraction Complement => new(1f - _value);

    public Fraction Midpoint(Fraction other) => new((_value + other._value) / 2f);

    public Option<Fraction> Toward(Fraction to, float progress) => Clamped(float.Lerp(_value, to._value, progress));

    public float Distance(Fraction to) => float.Abs(to._value - _value);

    public static Seq<Fraction> Partition(int count) => toSeq(Range(0, int.Max(count, 0))).Map(index => new Fraction(index / float.Max(count - 1, 1)));

    public static Fin<Fraction> Validated(float value) => Fault.Unless(value is >= 0f and <= 1f, UIReason.Range, value).Map(_ => new Fraction(value));

    public static Fraction Clamped(float value)
        => value switch {
            >= 0f and <= 1f => new(value),
            > 1f => MaxValue,
            _ => MinValue,
        };
}

[ValueObject<float>(SkipFactoryMethods = true, ConstructorAccessModifier = AccessModifier.Internal)]
public sealed partial class Factor {
    public static Factor Unit { get; } = new(1f);

    public static Fin<Factor> Validated(float value) => Fault.Unless(value is > 0f and < float.PositiveInfinity, UIReason.Range, value).Map(_ => new Factor(value));

    public static Factor Clamped(float value)
        => value switch {
            > 0f and < float.PositiveInfinity => new(value),
            > 0f => new(float.MaxValue),
            _ => new(float.Epsilon),
        };
}
