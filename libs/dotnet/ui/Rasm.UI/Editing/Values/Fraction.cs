using System.Numerics;
using System.Text.Json.Serialization;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using Rasm.UI.Mounting;

namespace Rasm.UI.Editing.Values;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<float>(SkipFactoryMethods = true, ConstructorAccessModifier = AccessModifier.Internal, AllowDefaultStructs = true, DefaultInstancePropertyName = nameof(MinValue))]
public readonly partial struct Fraction : IInterpolated<Fraction> {
    public static Fraction Half { get; } = new(0.5f);
    public static Fraction MaxValue { get; } = new(1f);

    public Fraction Complement => new(1f - _value);

    public Fraction Midpoint(Fraction other) => new((_value + other._value) / 2f);

    public Option<Fraction> Toward(Fraction to, float progress)
        => progress switch {
            float.NaN => None,
            _ => Clamped(float.Lerp(_value, to._value, progress)),
        };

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

public readonly record struct UnitPoint(Fraction X, Fraction Y) {
    public static UnitPoint Start { get; } = new(Fraction.MinValue, Fraction.MinValue);
    public static UnitPoint Center { get; } = new(Fraction.Half, Fraction.Half);
    public static UnitPoint Top { get; } = new(Fraction.Half, Fraction.MinValue);
    public static UnitPoint Bottom { get; } = new(Fraction.Half, Fraction.MaxValue);

    public Vector2 Vector => new((float)X, (float)Y);
}

public readonly record struct UnitLine(UnitPoint From, UnitPoint To);

public readonly record struct UnitRect(UnitPoint Low, UnitPoint High);

public sealed record ToneCurve {
    private readonly (double Low, double High, IInterpolation Curve) _fitted;

    [JsonConstructor]
    private ToneCurve(Seq<UnitPoint> knots) : this(Validated(knots).ThrowIfFail()) { }

    private ToneCurve(Seq<UnitPoint> knots, Seq<double> inputs, Seq<double> outputs)
        => (Knots, _fitted) = (knots, (inputs[0], inputs[inputs.Count - 1], inputs.Count switch {
            2 => Interpolate.Linear(inputs, outputs),
            _ => Interpolate.CubicSplineMonotone(inputs, outputs),
        }));

    public static ToneCurve Identity { get; } = new([UnitPoint.Start, new UnitPoint(Fraction.MaxValue, Fraction.MaxValue)]);

    public Seq<UnitPoint> Knots { get; }

    public Fraction At(Fraction input) => Fraction.Clamped((float)_fitted.Curve.Interpolate(double.Clamp((float)input, _fitted.Low, _fitted.High)));

    public static Fin<ToneCurve> Validated(Seq<UnitPoint> knots)
        => Fault.Unless(knots.Count >= 2 && knots.Zip(knots.Tail).ForAll(static pair => pair.First.X < pair.Second.X), UIReason.Order, knots)
            .Map(_ => new ToneCurve(knots.Strict(), knots.Map(static knot => (double)(float)knot.X).Strict(), knots.Map(static knot => (double)(float)knot.Y).Strict()));

    public bool Equals([System.Diagnostics.CodeAnalysis.NotNullWhen(true)] ToneCurve? other) => other is not null && Knots == other.Knots;

    public override int GetHashCode() => Knots.GetHashCode();
}
