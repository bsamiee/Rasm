using System.Numerics;
using MathNet.Numerics.Interpolation;
using Rasm.Skia.Mounting;

namespace Rasm.Skia.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<float>(ConstructorAccessModifier = AccessModifier.Internal, AllowDefaultStructs = true, DefaultInstancePropertyName = nameof(MinValue))]
[ValidationError<Fault<SkiaReason>>]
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

    public static Seq<Fraction> Partition(int count) {
        int intervals = int.Max(2, count) - 1;
        return toSeq(Enumerable.Range(0, int.Max(0, count))).Map(index => new Fraction((float)((double)index / intervals)));
    }

    public static Fraction Clamped(float value)
        => value switch {
            > 0f and <= 1f => new(value),
            > 1f => MaxValue,
            _ => MinValue,
        };

    [MethodShape]
    public static Fin<Fraction> Validated(float value) => TryCreate(value, out Fraction fraction, out Fault<SkiaReason>? fault) ? fraction : fault;

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float value)
        => (validationError, value) = value switch {
            0f => (null, 0f),
            > 0f and <= 1f => (null, value),
            _ => (Fault.Of(SkiaReason.Range, value), value),
        };
}

[ValueObject<float>(ConstructorAccessModifier = AccessModifier.Internal)]
[ValidationError<Fault<SkiaReason>>]
public sealed partial class Factor {
    public static Factor Unit { get; } = new(1f);

    public static Factor Clamped(float value)
        => value switch {
            > 0f and < float.PositiveInfinity => new(value),
            > 0f => new(float.MaxValue),
            _ => new(float.Epsilon),
        };

    [MethodShape]
    public static Fin<Factor> Validated(float value) => TryCreate(value, out Factor? factor, out Fault<SkiaReason>? fault) ? factor : fault;

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float value)
        => validationError = value is > 0f and < float.PositiveInfinity ? null : Fault.Of(SkiaReason.Range, value);
}

public readonly record struct UnitPoint(Fraction X, Fraction Y) : IInterpolated<UnitPoint> {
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

    public Option<UnitPoint> Toward(UnitPoint to, float progress)
        => float.IsFinite(progress) ? Some(Interpolate(to, progress)) : None;

    internal UnitPoint Interpolate(UnitPoint to, double progress) => new(X.Interpolate(to.X, progress), Y.Interpolate(to.Y, progress));

    public float Distance(UnitPoint to) => Vector2.Distance(Vector, to.Vector);

    public static UnitPoint Clamped(Vector2 point) => new(Fraction.Clamped(point.X), Fraction.Clamped(point.Y));
}

public readonly record struct UnitLine(UnitPoint From, UnitPoint To) : IInterpolated<UnitLine> {
    public UnitPoint At(Fraction at) => From.Interpolate(To, at);

    public Option<UnitLine> Toward(UnitLine to, float progress)
        => float.IsFinite(progress) ? Some(new UnitLine(From.Interpolate(to.From, progress), To.Interpolate(to.To, progress))) : None;

    public float Distance(UnitLine to) => float.Hypot(From.Distance(to.From), To.Distance(to.To));
}

public readonly record struct UnitRect(UnitPoint Low, UnitPoint High) : IInterpolated<UnitRect> {
    public static UnitRect Unit { get; } = new(UnitPoint.Start, UnitPoint.BottomTrailing);

    public UnitPoint Center => At(UnitPoint.Center);

    public UnitPoint At(UnitPoint anchor) => new(Low.X.Interpolate(High.X, anchor.X), Low.Y.Interpolate(High.Y, anchor.Y));

    public UnitRect Centered(UnitPoint center) {
        Vector2 extent = Vector2.Abs(High.Vector - Low.Vector);
        Vector2 start = Vector2.Clamp(center.Vector - extent / 2f, Vector2.Zero, Vector2.One - extent);
        return new(UnitPoint.Clamped(start), UnitPoint.Clamped(start + extent));
    }

    public Option<UnitRect> Toward(UnitRect to, float progress)
        => float.IsFinite(progress) ? Some(new UnitRect(Low.Interpolate(to.Low, progress), High.Interpolate(to.High, progress))) : None;

    public float Distance(UnitRect to) => float.Hypot(Low.Distance(to.Low), High.Distance(to.High));
}

[ComplexValueObject]
[ValidationError<Fault<SkiaReason>>]
public sealed partial class ToneCurve {
    public static ToneCurve Identity { get; } = new([UnitPoint.Start, UnitPoint.BottomTrailing]);

    public Seq<UnitPoint> Knots { get; }

    [IgnoreMember]
    private CubicSpline Curve => field ??= CubicSpline.InterpolatePchipSorted(
        [.. Knots.Map(static knot => (double)knot.X)], [.. Knots.Map(static knot => (double)knot.Y)]);

    public Fraction At(Fraction input) {
        UnitPoint first = Knots[0];
        UnitPoint last = Knots[^1];
        return input <= first.X ? first.Y : input >= last.X ? last.Y
            : Knots.Count is 2 ? first.Y.Interpolate(last.Y, Fraction.Progress(input, first.X, last.X))
            : Fraction.Clamped((float)Curve.Interpolate(input));
    }

    public Fin<ToneCurve> Reversed() => Validated(Knots.Rev().Map(static knot => knot with { X = knot.X.Complement }));

    [MethodShape]
    public static Fin<ToneCurve> Validated(Seq<UnitPoint> knots) => TryCreate(knots, out ToneCurve? curve, out Fault<SkiaReason>? fault) ? curve : fault;

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref Seq<UnitPoint> knots)
        => (validationError, knots) = knots.Strict() switch {
            var strict when strict.Count >= 2 && strict.Zip(strict.Tail).ForAll(static pair => pair.First.X < pair.Second.X) => (null, strict),
            var strict => (Fault.Of(SkiaReason.Order, strict), strict),
        };
}
