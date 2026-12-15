using System.Text.Json.Serialization;
using MathNet.Numerics.Interpolation;

namespace Rasm.UI.Editing.Values;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ToneCurve {
    private readonly double[] _inputs;
    private readonly IInterpolation _curve;

    [JsonConstructor]
    private ToneCurve(Seq<UnitPoint> knots) : this(Validated(knots).ThrowIfFail()) { }

    private ToneCurve(Seq<UnitPoint> knots, double[] inputs, double[] outputs) => (Knots, _inputs, _curve) = (knots, inputs, Fitted(inputs, outputs));

    public static ToneCurve Identity { get; } = new([UnitPoint.Start, new UnitPoint(Fraction.MaxValue, Fraction.MaxValue)]);

    public Seq<UnitPoint> Knots { get; }

    public Fraction At(Fraction input) => Fraction.Clamped((float)_curve.Interpolate(double.Clamp((float)input, _inputs[0], _inputs[^1])));

    public static Fin<ToneCurve> Validated(Seq<UnitPoint> knots)
        => Fault.Unless(knots.Count >= 2 && knots.Zip(knots.Tail).ForAll(static pair => pair.First.X < pair.Second.X), UIReason.Order, knots)
            .Map(_ => new ToneCurve(knots.Strict(), knots.Map(static knot => (double)(float)knot.X).ToArray(), knots.Map(static knot => (double)(float)knot.Y).ToArray()));

    public bool Equals(ToneCurve? other) => other is not null && Knots == other.Knots;

    public override int GetHashCode() => Knots.GetHashCode();

    private static IInterpolation Fitted(double[] inputs, double[] outputs)
        => inputs switch {
            [_, _] => LinearSpline.InterpolateSorted(inputs, outputs),
            _ => CubicSpline.InterpolatePchipSorted(inputs, outputs),
        };
}
