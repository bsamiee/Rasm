namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<float>(ConstructorAccessModifier = AccessModifier.Internal, AllowDefaultStructs = true, DefaultInstancePropertyName = nameof(MinValue))]
[ValidationError<Fault<EditingReason>>]
public readonly partial struct Fraction : IInterpolated<Fraction> {
    public static Fraction Half { get; } = new(0.5f);
    public static Fraction MaxValue { get; } = new(1f);

    public Fraction Complement => new(1f - _value);

    public Fraction Midpoint(Fraction other) => Interpolate(other, 0.5d);

    public Option<Fraction> Toward(Fraction to, float progress)
        => float.IsFinite(progress) ? Some(Interpolate(to, progress)) : None;

    internal Fraction Interpolate(Fraction to, double progress)
        => progress is 1d ? to : Clamped((float)double.FusedMultiplyAdd((double)to._value - _value, progress, _value));

    internal static double Progress(double at, Fraction low, Fraction high) => (at - low._value) / ((double)high._value - low._value);

    public float Distance(Fraction to) => float.Abs(to._value - _value);

    public static Seq<Fraction> Partition(int count, bool periodic = false) {
        int intervals = periodic ? int.Max(1, count) : int.Max(2, count) - 1;
        return toSeq(Enumerable.Range(0, int.Max(0, count))).Map(index => new Fraction((float)((double)index / intervals)));
    }

    public static Fraction Clamped(float value)
        => value switch {
            > 0f and <= 1f => new(value),
            > 1f => MaxValue,
            _ => MinValue,
        };

    [MethodShape]
    public static Fin<Fraction> Validated(float value) => TryCreate(value, out Fraction fraction, out Fault<EditingReason>? fault) ? fraction : fault;

    static partial void ValidateFactoryArguments(ref Fault<EditingReason>? validationError, ref float value)
        => (validationError, value) = value switch {
            0f => (null, 0f),
            > 0f and <= 1f => (null, value),
            _ => (Fault.Of(EditingReason.Range, value), value),
        };
}

[ValueObject<float>(ConstructorAccessModifier = AccessModifier.Internal)]
[ValidationError<Fault<EditingReason>>]
public sealed partial class Factor {
    public static Factor Unit { get; } = new(1f);

    public static Factor Clamped(float value)
        => value switch {
            > 0f and < float.PositiveInfinity => new(value),
            > 0f => new(float.MaxValue),
            _ => new(float.Epsilon),
        };

    [MethodShape]
    public static Fin<Factor> Validated(float value) => TryCreate(value, out Factor? factor, out Fault<EditingReason>? fault) ? factor : fault;

    static partial void ValidateFactoryArguments(ref Fault<EditingReason>? validationError, ref float value)
        => validationError = value is > 0f and < float.PositiveInfinity ? null : Fault.Of(EditingReason.Range, value);
}
