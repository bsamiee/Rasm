namespace Rasm.UI.Editing.Quantities;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ScaleCurve {
    internal double Warped(double value)
        => this switch {
            Linear or Periodic => value,
            Log { Base: var radix } => double.Log(value, radix),
            SymmetricLog { Threshold: var threshold } => double.CopySign(double.LogP1(double.Abs(value) / threshold), value),
            Power { Exponent: var exponent } => double.CopySign(double.Pow(double.Abs(value), exponent), value),
        };

    internal double Unwarped(double warped)
        => this switch {
            Linear or Periodic => warped,
            Log { Base: var radix } => double.Pow(radix, warped),
            SymmetricLog { Threshold: var threshold } => double.CopySign(threshold * double.ExpM1(double.Abs(warped)), warped),
            Power { Exponent: var exponent } => double.CopySign(double.Pow(double.Abs(warped), 1d / exponent), warped),
        };

    public sealed record Linear : ScaleCurve;

    public sealed record Log(double Base = 10d) : ScaleCurve;

    public sealed record SymmetricLog(double Threshold) : ScaleCurve;

    public sealed record Power(double Exponent) : ScaleCurve;

    public sealed record Periodic(double Period) : ScaleCurve;
}
