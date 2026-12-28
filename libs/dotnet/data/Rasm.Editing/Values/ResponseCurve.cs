namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<EditingReason>>]
public sealed partial class ResponseCurve {
    public static ResponseCurve Identity { get; } = new([UnitPoint.Start, UnitPoint.BottomTrailing], ResponseBlend.Smooth);

    public Seq<UnitPoint> Knots { get; }
    public ResponseBlend Blend { get; }

    [IgnoreMember]
    public Response<double> Response => field ??= new(Knots.Map(static knot => new Knot<double>((float)knot.X, (float)knot.Y))) { Blend = Blend };

    public Fraction At(Fraction input) => Response.At((float)input).Map(static level => Fraction.Clamped((float)level)).IfNone(input);

    // --- [CHANGES]

    public Fin<ResponseCurve> Reversed()
        => Validated(Blend == ResponseBlend.Step
            ? Knots.Rev().Zip(Fraction.MinValue.Cons(Knots.Tail.Rev().Map(static knot => knot.X.Complement)), static (knot, at) => knot with { X = at })
            : Knots.Rev().Map(static knot => knot with { X = knot.X.Complement }), Blend);

    public Fin<ResponseCurve> With(Seq<UnitPoint> knots) => Validated(knots, Blend);

    public Fin<ResponseCurve> With(ResponseBlend blend) => Validated(Knots, blend);

    [MethodShape]
    public static Fin<ResponseCurve> Validated(Seq<UnitPoint> knots, ResponseBlend blend)
        => TryCreate(knots, blend, out ResponseCurve? curve, out Fault<EditingReason>? fault) ? curve : fault;

    public static Fin<ResponseCurve> Validated(Seq<UnitPoint> knots) => Validated(knots, ResponseBlend.Smooth);

    public static Fin<ResponseCurve> Of(Response<double> response)
        => Validated(response.Knots.Map(static knot => new UnitPoint(Fraction.Clamped((float)knot.At), Fraction.Clamped((float)knot.Value))), response.Blend);

    static partial void ValidateFactoryArguments(ref Fault<EditingReason>? validationError, ref Seq<UnitPoint> knots, ref ResponseBlend blend)
        => (validationError, knots) = knots.Strict() switch {
            { Count: < 2 } few => (Fault.Of(EditingReason.Missing, few), few),
            var strict when strict.Zip(strict.Tail).ForAll(static pair => pair.First.X <= pair.Second.X) => (null, strict),
            var strict => (Fault.Of(EditingReason.Order, strict), strict),
        };
}
