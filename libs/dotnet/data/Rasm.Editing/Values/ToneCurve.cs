using MathNet.Numerics.Interpolation;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<EditingReason>>]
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
    public static Fin<ToneCurve> Validated(Seq<UnitPoint> knots) => TryCreate(knots, out ToneCurve? curve, out Fault<EditingReason>? fault) ? curve : fault;

    static partial void ValidateFactoryArguments(ref Fault<EditingReason>? validationError, ref Seq<UnitPoint> knots)
        => (validationError, knots) = knots.Strict() switch {
            var strict when strict.Count >= 2 && strict.Zip(strict.Tail).ForAll(static pair => pair.First.X < pair.Second.X) => (null, strict),
            var strict => (Fault.Of(EditingReason.Order, strict), strict),
        };
}
