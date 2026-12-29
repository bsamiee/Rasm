using MathNet.Numerics;
using MathNet.Numerics.RootFinding;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<EditingReason>>]
public sealed partial class Easing {
    public static Easing Linear { get; } = new(0d, 0d, 1d, 1d);
    public static Easing Ease { get; } = new(0.25d, 0.1d, 0.25d, 1d);
    public static Easing EaseIn { get; } = new(0.42d, 0d, 1d, 1d);
    public static Easing EaseOut { get; } = new(0d, 0d, 0.58d, 1d);
    public static Easing EaseInOut { get; } = new(0.42d, 0d, 0.58d, 1d);
    public static Easing Smoothstep { get; } = new(1d / 3d, 0d, 2d / 3d, 1d);

    public double X1 { get; }
    public double Y1 { get; }
    public double X2 { get; }
    public double Y2 { get; }

    [MethodShape]
    public static Fin<Easing> Validated(double x1, double y1, double x2, double y2) => TryCreate(x1, y1, x2, y2, out Easing? made, out Fault<EditingReason>? fault) ? made : fault;

    static partial void ValidateFactoryArguments(ref Fault<EditingReason>? validationError, ref double x1, ref double y1, ref double x2, ref double y2)
        => validationError = x1 is >= 0d and <= 1d && x2 is >= 0d and <= 1d && double.IsFinite(y1) && double.IsFinite(y2)
            ? null : Fault.Of(EditingReason.Range, (x1, y1, x2, y2));

    public Option<(double Progress, double Slope)> At(double time) {
        bool reversed = time > 0.5d;
        (double x1, double x2, double y1, double y2, double elapsed) = reversed ? (1d - X2, 1d - X1, 1d - Y2, 1d - Y1, 1d - time) : (X1, X2, Y1, Y2, time);
        return (elapsed, x1.CompareTo(y1), x2.CompareTo(y2)) switch {
            (_, 0, 0) => Some((time, 1d)),
            (0d, _, _) => Some((time, AtStart(x1, x2, y1, y2))),
            _ => Parameter().Map(Sample),
        };

        Option<double> Parameter() {
            double accuracy = double.Max(double.Epsilon, Precision.DoublePrecision * elapsed);
            int iterations = 1 - double.ILogB(accuracy);
            return (x1, x2) switch {
                (0d, 0d) => Some(double.Cbrt(elapsed)),
                (1d, 0d) when double.Cbrt(1d - 2d * elapsed) is var mirror => Some(elapsed / (1d + mirror + mirror * mirror)),
                _ => Brent.TryFindRoot(Residual, 0d, 1d, accuracy, iterations, out double root)
                    || Bisection.TryFindRoot(Residual, 0d, 1d, accuracy, iterations, out root) ? Some(root) : None,
            };
        }

        double Residual(double at) => (Cubic(x1, x2, at) - elapsed) / elapsed;

        (double, double) Sample(double at) {
            double remain = 1d - at;
            double square = at * at;
            double cross = 2d * at * remain;
            double run = double.Lerp(double.Lerp(square, cross, x2), double.Lerp((remain - at) * (remain - at), remain * remain, x2), x1);
            double scale = double.Max(1d, double.Max(double.Abs(y1), double.Abs(y2)));
            double first = y1 / scale;
            double second = y2 / scale;
            double rise = remain * (remain - 2d * at) * first + at * (2d * remain - at) * second + square / scale;
            double slope = run is not 0d ? rise / run * scale
                : double.CopySign(double.PositiveInfinity, rise is not 0d ? rise : 1d / scale - first - second);
            double progress = Cubic(y1, y2, at);
            return (reversed ? 1d - progress : progress, slope);
        }
    }

    private static double AtStart(double x1, double x2, double y1, double y2) => (Lead(x1, x2), Lead(y1, y2)) switch {
        ((var h, var run), (var v, var rise)) when h == v => rise / run,
        ((var h, _), (var v, var rise)) when v < h => double.CopySign(double.PositiveInfinity, rise),
        _ => 0d,
    };

    private static (int Degree, double Coefficient) Lead(double first, double second)
        => first is not 0d ? (1, first) : second is not 0d ? (2, second) : (3, 1d);

    private static double Cubic(double first, double second, double time) {
        double inverse = 1d - time;
        return 3d * time * inverse * inverse * first + 3d * time * time * inverse * second + time * time * time;
    }
}
