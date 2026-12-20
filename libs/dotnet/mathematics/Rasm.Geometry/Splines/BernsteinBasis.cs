using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics.Distributions;

namespace Rasm.Geometry.Splines;

// --- [OPERATIONS] --------------------------------------------------------------------------

internal static class BernsteinBasis {
    private static void Fill(double t, Span<double> weights) {
        int degree = weights.Length - 1;
        switch ((t, degree <= 24 && double.IsFinite(t))) {
            case (0d, _):
                weights.Clear();
                weights[0] = 1d;
                return;
            case (1d, _):
                weights.Clear();
                weights[degree] = 1d;
                return;
            case (_, true):
                Span<double> scratch = stackalloc double[degree + 1];
                scratch[0] = 1d;
                Advance(scratch, weights, 1, degree, 1d - t, t);
                return;
            default:
                double outside = double.Max(-t, t - 1d);
                double mass = 1d + 2d * double.Max(outside, 0d);
                FillLarge(weights, 0, degree + 1, t, degree, outside, outside / mass, degree * double.Log(mass));
                return;
        }
    }

    internal static void FillWithDerivative(double t, Span<double> values, Span<double> weights) {
        Fill(t, values);
        int degree = weights.Length - 1;
        switch (degree) {
            case 0:
                weights[0] = 0d;
                return;
            case 1:
                weights[0] = -1d;
                weights[1] = 1d;
                return;
            default: {
                    using SpanOwner<double> rented = degree > 32 ? SpanOwner<double>.Allocate(degree) : SpanOwner<double>.Empty;
                    Span<double> lower = degree > 32 ? rented.Span : stackalloc double[degree];
                    Fill(t, lower);
                    weights[0] = -degree * lower[0];
                    TensorPrimitives.Subtract(lower[..(degree - 1)], lower[1..], weights[1..degree]);
                    TensorPrimitives.Multiply(weights[1..degree], degree, weights[1..degree]);
                    weights[degree] = degree * lower[degree - 1];
                    return;
                }
        }
    }

    internal static void Blend<T>(ReadOnlySpan<T> rows, double at, Span<double> weights, Span<T> result) where T : unmanaged {
        switch (at) {
            case 0d:
                rows[..result.Length].CopyTo(result);
                return;
            case 1d:
                rows[^result.Length..].CopyTo(result);
                return;
            default:
                Fill(at, weights);
                Contract(rows, weights, result);
                return;
        }
    }

    internal static void Contract<T>(ReadOnlySpan<T> rows, ReadOnlySpan<double> weights, Span<T> result) where T : unmanaged {
        Span<double> components = MemoryMarshal.Cast<T, double>(result);
        components.Clear();
        Accumulate(MemoryMarshal.Cast<T, double>(rows), components.Length, weights, 0, weights.Length, components);
    }

    private static void Advance(Span<double> source, Span<double> destination, int step, int degree, double complement, double t) {
        switch ((step > degree, int.IsEvenInteger(degree))) {
            case (true, true):
                source.CopyTo(destination);
                return;
            case (true, false):
                return;
            default:
                destination[0] = complement * source[0];
                TensorPrimitives.Multiply(source[1..step], complement, destination[1..step]);
                TensorPrimitives.MultiplyAdd(source[..(step - 1)], t, destination[1..step], destination[1..step]);
                destination[step] = t * source[step - 1];
                Advance(destination, source, step + 1, degree, complement, t);
                return;
        }
    }

    private static void FillLarge(Span<double> weights, int start, int count, double t, int degree, double outside, double probability, double logScale) {
        switch (count) {
            case <= 0:
                return;
            case 1:
                int negative = t < 0d ? start : degree - start;
                weights[start] = outside switch {
                    <= 0d => Binomial.PMF(t, degree, start),
                    _ when double.IsFinite(probability) => double.CopySign(double.Exp(Binomial.PMFLn(probability, degree, negative) + logScale), int.IsEvenInteger(negative) ? 1d : -1d),
                    _ => double.NaN,
                };
                return;
            default:
                int half = count / 2;
                FillLarge(weights, start, half, t, degree, outside, probability, logScale);
                FillLarge(weights, start + half, count - half, t, degree, outside, probability, logScale);
                return;
        }
    }

    private static void Accumulate(ReadOnlySpan<double> rows, int width, ReadOnlySpan<double> weights, int start, int count, Span<double> destination) {
        switch (count) {
            case <= 0:
                return;
            case 1:
                switch (weights[start]) {
                    case 0d:
                        return;
                    case var weight:
                        TensorPrimitives.MultiplyAdd(rows.Slice(start * width, width), weight, destination, destination);
                        return;
                }

            default:
                int half = count / 2;
                Accumulate(rows, width, weights, start, half, destination);
                Accumulate(rows, width, weights, start + half, count - half, destination);
                return;
        }
    }
}
