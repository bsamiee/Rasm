using System.Text.Json.Serialization;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;

namespace Rasm.UI.Editing.Values;

// --- [MODELS] --------------------------------------------------------------------------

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

    public bool Equals(ToneCurve? other) => other is not null && Knots == other.Knots;

    public override int GetHashCode() => Knots.GetHashCode();
}
