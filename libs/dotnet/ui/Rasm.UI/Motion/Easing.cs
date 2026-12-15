using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.UI.Editing.Values;
using SuperLinq;

namespace Rasm.UI.Motion;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class Easing {
    public static Easing Linear { get; } = new(0d, 0d, 1d, 1d);
    public static Easing Ease { get; } = new(0.25d, 0.1d, 0.25d, 1d);
    public static Easing EaseIn { get; } = new(0.42d, 0d, 1d, 1d);
    public static Easing EaseOut { get; } = new(0d, 0d, 0.58d, 1d);
    public static Easing EaseInOut { get; } = new(0.42d, 0d, 0.58d, 1d);
    public static Easing Smoothstep { get; } = new(1d / 3d, 0d, 2d / 3d, 1d);

    private static readonly double s_accuracy = MathF.BitIncrement(1f) - 1f;

    public double X1 { get; }
    public double Y1 { get; }
    public double X2 { get; }
    public double Y2 { get; }

    public static Fin<Easing> Validated(double x1, double y1, double x2, double y2)
        => Fault.Unless(x1 is >= 0d and <= 1d && x2 is >= 0d and <= 1d && double.IsFinite(y1) && double.IsFinite(y2), UIReason.Range, (x1, y1, x2, y2)).Map(_ => new Easing(x1, y1, x2, y2));

    [IgnoreMember]
    private (Polynomial Across, Polynomial Up)[] Orders
        => field ??= [.. SuperEnumerable.Generate((Across: Cubic(X1, X2), Up: Cubic(Y1, Y2)), static held => (held.Across.Differentiate(), held.Up.Differentiate())).Take(4)];

    public Option<(double Progress, double Slope)> At(Fraction time)
        => ((double)(float)time, Orders[0]) switch {
            (var at, var (across, up)) when across.Equals(up) => Some((at, 1d)),
            (var at, _) when at is 0d or 1d => Some((at, Slope(at))),
            (var at, var (across, up)) => Brent.TryFindRoot(s => across.Evaluate(s) - at, 0d, 1d, s_accuracy, maxIterations: 64, out double s) ? Some((up.Evaluate(s), Slope(s))) : None,
        };

    private double Slope(double s)
        => Orders.Skip(1)
            .Select(rate => (Run: rate.Across.Evaluate(s), Rise: rate.Up.Evaluate(s)))
            .Where(static held => held is not (0d, 0d))
            .Select(static held => held.Rise / held.Run)
            .First();

    private static Polynomial Cubic(double first, double second) => new(0d, 3d * first, 3d * (second - 2d * first), 1d + 3d * (first - second));
}
