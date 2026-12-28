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

    private const int Block = 128;

    public double Warped(double value) {
        Span<double> single = [value];
        Warp(single);
        return single[0];
    }

    public double Unwarped(double warped) {
        Span<double> single = [warped];
        Unwarp(single);
        return single[0];
    }

    public void Warp(Span<double> values) {
        switch (this) {
            case Linear:
            case Periodic:
                break;
            case Log { Base: > 0d and not 1d and < double.PositiveInfinity and var radix }:
                TensorPrimitives.Log(values, values);
                TensorPrimitives.Divide(values, double.Log(radix), values);
                break;
            case SymmetricLog { Threshold: > 0d and < double.PositiveInfinity and var threshold }:
                foreach (ref double value in values) value = double.CopySign(SpecialFunctions.Log1p(double.Abs(value) / threshold), value);
                break;
            case Power { Exponent: > 0d and < double.PositiveInfinity and var exponent }:
                Raise(values, exponent);
                break;
            case Log:
            case SymmetricLog:
            case Power:
                values.Fill(double.NaN);
                break;
        }
    }

    public void Unwarp(Span<double> warped) {
        switch (this) {
            case Linear:
            case Periodic:
                break;
            case Log { Base: > 0d and not 1d and < double.PositiveInfinity and var radix }:
                TensorPrimitives.Pow(radix, warped, warped);
                break;
            case SymmetricLog { Threshold: > 0d and < double.PositiveInfinity and var threshold }:
                foreach (ref double value in warped) value = double.CopySign(threshold * SpecialFunctions.Expm1(double.Abs(value)), value);
                break;
            case Power { Exponent: > 0d and < double.PositiveInfinity and var exponent }:
                Raise(warped, 1d / exponent);
                break;
            case Log:
            case SymmetricLog:
            case Power:
                warped.Fill(double.NaN);
                break;
        }
    }

    private static void Raise(Span<double> values, double exponent) {
        Span<double> room = stackalloc double[int.Min(values.Length, Block)];
        for (int start = 0; start < values.Length; start += Block) {
            Span<double> signed = values[start..int.Min(values.Length, start + Block)];
            Span<double> magnitudes = room[..signed.Length];
            TensorPrimitives.Abs(signed, magnitudes);
            TensorPrimitives.Pow(magnitudes, exponent, magnitudes);
            TensorPrimitives.CopySign(magnitudes, signed, signed);
        }
    }
}
