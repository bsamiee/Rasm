using System.Numerics;
using System.Numerics.Tensors;
using MathNet.Numerics;

namespace Rasm.Editing.Quantities;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ScaleCurve {
    public sealed record Linear : ScaleCurve;

    public sealed record Log(double Base = 10d) : ScaleCurve;

    public sealed record SymmetricLog(double Threshold) : ScaleCurve;

    public sealed record Power(double Exponent) : ScaleCurve;

    public sealed record Periodic(double Period) : ScaleCurve;

    public double Warped(double value) => Transform(value, inverse: false);

    public double Unwarped(double warped) => Transform(warped, inverse: true);

    public void Warp(Span<double> values) => Transform(values, inverse: false);

    public void Unwarp(Span<double> warped) => Transform(warped, inverse: true);

    private double Transform(double value, bool inverse) {
        Span<double> single = [value];
        Transform(single, inverse);
        return single[0];
    }

    private void Transform(Span<double> values, bool inverse) {
        switch (this) {
            case Linear:
            case Periodic:
                break;
            case Log { Base: > 0d and not 1d and < double.PositiveInfinity and var radix }:
                if (inverse)
                    TensorPrimitives.Pow(radix, values, values);
                else
                    TensorPrimitives.Log(values, radix, values);

                break;
            case SymmetricLog { Threshold: > 0d and < double.PositiveInfinity and var threshold }:
                foreach (ref double value in values)
                    value = double.CopySign(inverse ? threshold * SpecialFunctions.Expm1(double.Abs(value)) : SpecialFunctions.Log1p(double.Abs(value) / threshold), value);
                break;
            case Power { Exponent: > 0d and < double.PositiveInfinity and var exponent }:
                double power = inverse ? 1d / exponent : exponent;
                Span<double> room = stackalloc double[Vector<double>.Count];
                while (!values.IsEmpty) {
                    Span<double> signed = values[..int.Min(room.Length, values.Length)];
                    Span<double> magnitudes = room[..signed.Length];
                    TensorPrimitives.Abs(signed, magnitudes);
                    TensorPrimitives.Pow(magnitudes, power, magnitudes);
                    TensorPrimitives.CopySign(magnitudes, signed, signed);
                    values = values[signed.Length..];
                }

                break;
            case Log:
            case SymmetricLog:
            case Power:
                values.Fill(double.NaN);
                break;
        }
    }
}
