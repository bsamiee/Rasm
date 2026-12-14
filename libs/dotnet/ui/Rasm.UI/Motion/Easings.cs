using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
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

    public Option<(double Progress, double Slope)> At(Fraction time) {
        (double at, (Polynomial across, Polynomial up)) = ((float)time, Orders[0]);
        double Slope(double s) {
            (double run, double rise) = Orders.Skip(1).Select(rate => (Run: rate.Across.Evaluate(s), Rise: rate.Up.Evaluate(s))).First(static held => held is not (0d, 0d));
            return rise / run;
        }

        return across.Equals(up) ? Some((at, 1d))
            : at is 0d or 1d ? Some((at, Slope(at)))
            : Brent.TryFindRoot(s => across.Evaluate(s) - at, 0d, 1d, s_accuracy, maxIterations: 64, out double s) ? Some((up.Evaluate(s), Slope(s)))
            : None;
    }

    private static Polynomial Cubic(double first, double second) => new(0d, 3d * first, 3d * (second - 2d * first), 1d + 3d * (first - second));
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record TimingCurve {

    // --- [SAMPLING]

    internal abstract Option<(double Progress, double Rate)> At(NodaTime.Duration elapsed);

    internal virtual bool Settled(NodaTime.Duration elapsed) => At(elapsed).IsNone;

    internal virtual TimingCurve WithVelocity(double velocity) => this;

    internal bool Animates => Map(instant: false, eased: true, spring: true, decay: true);

    private static Option<(double Progress, double Rate)> Oscillated(double damping, double phase, double start, Factor rest) {
        double root = double.Sqrt(double.Abs((1d - damping) * (1d + damping)));
        double angle = root * phase;
        double decay = double.Exp(-phase * (damping > 1d ? 1d / (damping + root) : damping));
        (double even, double odd) = damping switch {
            < 1d => (decay * double.Cos(angle), decay * double.Sin(angle) / root),
            > 1d => Overdamped(),
            _ => (decay, phase * decay),
        };
        double remaining = even + (damping - start) * odd;
        double rate = start * even + (1d - damping * start) * odd;
        double left = double.Max(double.Abs(remaining), double.Abs(rate));
        return double.IsFinite(left) && left >= (float)rest ? Some((1d - remaining, rate)) : None;

        (double Even, double Odd) Overdamped() {
            double ratio = double.Tanh(angle);
            double mean = decay / (1d + ratio);
            return (mean, mean * ratio / root);
        }
    }

    // --- [CASES]

    public sealed record Instant : TimingCurve {
        internal override Option<(double Progress, double Rate)> At(NodaTime.Duration elapsed) => None;
    }

    public sealed record Eased(NodaTime.Duration Length, Easing Easing) : TimingCurve {
        internal override Option<(double Progress, double Rate)> At(NodaTime.Duration elapsed)
            => Settled(elapsed) ? None : Fraction.Validated((float)(elapsed / Length)).ToOption().Bind(Easing.At).Map(sampled => (sampled.Progress, sampled.Slope / Length.TotalSeconds));

        internal override bool Settled(NodaTime.Duration elapsed) => elapsed < NodaTime.Duration.Zero || elapsed >= Length;
    }

    public sealed record Spring(NodaTime.Duration Response, Factor Damping, Factor Rest) : TimingCurve {
        public double Initial { get; init; }

        private double Frequency => double.Tau / Response.TotalSeconds;

        internal override Option<(double Progress, double Rate)> At(NodaTime.Duration elapsed)
            => Response > NodaTime.Duration.Zero && elapsed >= NodaTime.Duration.Zero
                ? Oscillated((float)Damping, double.Tau * (elapsed / Response), Initial / Frequency, Rest).Map(moved => (moved.Progress, Frequency * moved.Rate))
                : None;

        internal override TimingCurve WithVelocity(double velocity) => this with { Initial = double.IsFinite(velocity) ? velocity : 0d };
    }

    public sealed record Decay(NodaTime.Duration TimeConstant, Factor Rest) : TimingCurve {
        private readonly Option<double> _initial;

        public double Initial { get => _initial.IfNone(TimeConstant > NodaTime.Duration.Zero ? 1d / TimeConstant.TotalSeconds : 0d); init => _initial = value; }

        internal override Option<(double Progress, double Rate)> At(NodaTime.Duration elapsed)
            => TimeConstant > NodaTime.Duration.Zero && elapsed >= NodaTime.Duration.Zero
                ? Oscillated(1d, elapsed / TimeConstant, Initial * TimeConstant.TotalSeconds, Rest).Map(moved => (moved.Progress, moved.Rate / TimeConstant.TotalSeconds))
                : None;

        internal override TimingCurve WithVelocity(double velocity) => this with { Initial = double.IsFinite(velocity) ? velocity : 0d };
    }
}
