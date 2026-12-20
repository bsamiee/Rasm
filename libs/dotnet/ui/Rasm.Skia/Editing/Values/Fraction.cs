using System.Numerics;
using System.Text.Json.Serialization;
using MathNet.Numerics.Interpolation;
using Rasm.Skia.Mounting;

namespace Rasm.Skia.Editing.Values;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<float>(ConstructorAccessModifier = AccessModifier.Internal, AllowDefaultStructs = true, DefaultInstancePropertyName = nameof(MinValue))]
[ValidationError<Fault<SkiaReason>>]
public readonly partial struct Fraction : IInterpolated<Fraction> {
    public static Fraction Half { get; } = new(0.5f);
    public static Fraction MaxValue { get; } = new(1f);

    public Fraction Complement => new(1f - _value);

    public Fraction Midpoint(Fraction other) => new((_value + other._value) / 2f);

    public Option<Fraction> Toward(Fraction to, float progress) => float.IsFinite(progress) ? Some(Clamped(float.Lerp(_value, to._value, progress))) : None;

    public float Distance(Fraction to) => float.Abs(to._value - _value);

    public static Seq<Fraction> Partition(int count) => toSeq(Range(0, int.Max(count, 0))).Map(index => new Fraction(index / float.Max(count - 1, 1)));

    [MethodShape]
    public static Fin<Fraction> Validated(float value) => TryCreate(value, out Fraction fraction, out Fault<SkiaReason>? fault) ? fraction : fault;

    public static Fraction Clamped(float value)
        => value switch {
            >= 0f and <= 1f => new(value),
            > 1f => MaxValue,
            _ => MinValue,
        };

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float value) => validationError = value is >= 0f and <= 1f ? null : Fault.Of(SkiaReason.Range, value);
}

[ValueObject<float>(ConstructorAccessModifier = AccessModifier.Internal)]
[ValidationError<Fault<SkiaReason>>]
public sealed partial class Factor {
    public static Factor Unit { get; } = new(1f);

    [MethodShape]
    public static Fin<Factor> Validated(float value) => TryCreate(value, out Factor? factor, out Fault<SkiaReason>? fault) ? factor : fault;

    public static Factor Clamped(float value)
        => value switch {
            > 0f and < float.PositiveInfinity => new(value),
            > 0f => new(float.MaxValue),
            _ => new(float.Epsilon),
        };

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float value)
        => validationError = value is > 0f and < float.PositiveInfinity ? null : Fault.Of(SkiaReason.Range, value);
}

public readonly record struct UnitPoint(Fraction X, Fraction Y) {
    public static UnitPoint Start { get; } = new(Fraction.MinValue, Fraction.MinValue);
    public static UnitPoint Center { get; } = new(Fraction.Half, Fraction.Half);
    public static UnitPoint Top { get; } = new(Fraction.Half, Fraction.MinValue);
    public static UnitPoint Bottom { get; } = new(Fraction.Half, Fraction.MaxValue);
    public static UnitPoint Leading { get; } = new(Fraction.MinValue, Fraction.Half);
    public static UnitPoint Trailing { get; } = new(Fraction.MaxValue, Fraction.Half);
    public static UnitPoint TopTrailing { get; } = new(Fraction.MaxValue, Fraction.MinValue);
    public static UnitPoint BottomLeading { get; } = new(Fraction.MinValue, Fraction.MaxValue);
    public static UnitPoint BottomTrailing { get; } = new(Fraction.MaxValue, Fraction.MaxValue);

    public Vector2 Vector => new((float)X, (float)Y);

    public static UnitPoint Clamped(Vector2 point) => new(Fraction.Clamped(point.X), Fraction.Clamped(point.Y));
}

public readonly record struct UnitLine(UnitPoint From, UnitPoint To);

public readonly record struct UnitRect(UnitPoint Low, UnitPoint High) : IInterpolated<UnitRect> {
    public UnitPoint Center => new(Low.X.Midpoint(High.X), Low.Y.Midpoint(High.Y));

    public UnitRect Centered(UnitPoint center) {
        Vector2 extent = Vector2.Abs(High.Vector - Low.Vector);
        Vector2 start = Vector2.Clamp(center.Vector - extent / 2f, Vector2.Zero, Vector2.One - extent);
        return new(UnitPoint.Clamped(start), UnitPoint.Clamped(start + extent));
    }

    public Option<UnitRect> Toward(UnitRect to, float progress)
        => float.IsFinite(progress)
            ? Some(new UnitRect(UnitPoint.Clamped(Vector2.Lerp(Low.Vector, to.Low.Vector, progress)), UnitPoint.Clamped(Vector2.Lerp(High.Vector, to.High.Vector, progress))))
            : None;

    public float Distance(UnitRect to) => float.Hypot(Vector2.Distance(Low.Vector, to.Low.Vector), Vector2.Distance(High.Vector, to.High.Vector));
}

public sealed record ToneCurve {
    private readonly (double Low, double High, IInterpolation Curve) _fitted;

    [JsonConstructor]
    private ToneCurve(Seq<UnitPoint> knots) : this(Validated(knots).ThrowIfFail()) { }

    private ToneCurve(Seq<UnitPoint> knots, double[] inputs, double[] outputs)
        => (Knots, _fitted) = (knots, (inputs[0], inputs[^1], inputs.Length switch {
            2 => LinearSpline.InterpolateSorted(inputs, outputs),
            _ => CubicSpline.InterpolatePchipSorted(inputs, outputs),
        }));

    public static ToneCurve Identity { get; } = new([UnitPoint.Start, UnitPoint.BottomTrailing]);

    public Seq<UnitPoint> Knots { get; }

    public Fraction At(Fraction input) => Fraction.Clamped((float)_fitted.Curve.Interpolate(double.Clamp((float)input, _fitted.Low, _fitted.High)));

    [MethodShape]
    public static Fin<ToneCurve> Validated(Seq<UnitPoint> knots) {
        Seq<UnitPoint> strict = knots.Strict();
        return Fault.Unless(strict.Count >= 2 && strict.Zip(strict.Tail).ForAll(static pair => pair.First.X < pair.Second.X), SkiaReason.Order, strict)
            .Map(_ => new ToneCurve(strict, [.. strict.Map(static knot => (double)(float)knot.X)], [.. strict.Map(static knot => (double)(float)knot.Y)]));
    }

    public bool Equals([System.Diagnostics.CodeAnalysis.NotNullWhen(true)] ToneCurve? other) => other is not null && Knots == other.Knots;

    public override int GetHashCode() => Knots.GetHashCode();
}
