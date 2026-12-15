using Rasm.UI.Editing.Values;
using UnitsNet.Units;

namespace Rasm.UI.Editing.Quantities;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Scale(Quantity Quantity) {
    public static Scale Free { get; } = new(new Quantity.Number());
    public static Scale Count { get; } = new(new Quantity.Number(Places: 0)) { Step = 1d };
    public static Scale Percent { get; } = new(new Quantity.Unit(RatioUnit.Percent)) { Low = 0d, High = 1d };
    public static Scale Length { get; } = new(new Quantity.Length());
    public static Scale Angle { get; } = new(new Quantity.Angle());

    public double Low { get; init; } = double.NegativeInfinity;
    public double High { get; init; } = double.PositiveInfinity;
    public Option<(double Low, double High)> Usual { get; init; }
    public double Step { get; init; }
    public double Origin { get; init; }
    public ScaleCurve Curve { get; init; } = new ScaleCurve.Linear();
    public Seq<double> Snaps { get; init; }

    internal (double Low, double High) Ends => Usual.IfNone((Low, High));

    private double Span => Curve.Warped(Ends.High) - Curve.Warped(Ends.Low);

    public Scale Within(double low, double high) => this with { Low = low, High = high };

    public Scale Above(double low) => this with { Low = low };

    public double Moved(double value, double share, Gear gear)
        => Span switch {
            > 0d and < double.PositiveInfinity and var span => Settled(Curve.Unwarped(Curve.Warped(value) + share * gear.Factor * span), gear),
            _ => value,
        };

    public double Nudged(double value, int steps, Gear gear) => Settled(value + steps * Step * gear.Factor, gear);

    public Fraction Share(double value)
        => Span switch {
            > 0d and < double.PositiveInfinity and var span => Fraction.Clamped((float)((Curve.Warped(value) - Curve.Warped(Ends.Low)) / span)),
            _ => Fraction.MinValue,
        };

    private double Settled(double value, Gear gear) => Snapped(Bounded(Quantized(value, Step * gear.Factor)));

    private double Quantized(double value, double grid)
        => grid switch {
            > 0d => Origin + double.Round((value - Origin) / grid, MidpointRounding.ToEven) * grid,
            _ => value,
        };

    private double Bounded(double value)
        => (Curve, Low) switch {
            (ScaleCurve.Periodic { Period: > 0d and var period }, > double.NegativeInfinity and var start) => value - period * double.Floor((value - start) / period),
            (ScaleCurve.Periodic { Period: > 0d and var period }, _) => value - period * double.Floor((value - Origin) / period),
            (ScaleCurve.Periodic or ScaleCurve.Linear or ScaleCurve.Log or ScaleCurve.SymmetricLog or ScaleCurve.Power, _) => double.Min(double.Max(value, Low), High),
        };

    private double Snapped(double value) => Snaps.Find(snap => double.Abs(value - snap) <= Step).IfNone(value);
}
