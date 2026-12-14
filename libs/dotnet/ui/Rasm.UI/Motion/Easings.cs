using MathNet.Numerics.RootFinding;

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

    public Option<(double Progress, double Slope)> At(Fraction time) {
        (double at, Cubic across, Cubic up) = ((float)time, Cubic.Of(X1, X2), Cubic.Of(Y1, Y2));
        return across.Equals(up) ? Some((at, 1d))
            : at is 0d or 1d ? Some((at, up.Slope(at, across)))
            : Brent.TryFindRoot(s => across.At(s) - at, 0d, 1d, s_accuracy, maxIterations: 64, out double s) ? Some((up.At(s), up.Slope(s, across)))
            : None;
    }

    private readonly record struct Cubic(double Third, double Second, double First) {
        internal static Cubic Of(double first, double second) => new(1d + (3d * (first - second)), 3d * (second - (2d * first)), 3d * first);

        internal double At(double s) => ((((Third * s) + Second) * s) + First) * s;

        internal double Slope(double s, Cubic across) => (across.Tangent(s), Tangent(s), across.Curvature(s), Curvature(s)) switch {
            (0d, 0d, 0d, 0d) => Third / across.Third,
            (0d, 0d, var run, var rise) => rise / run,
            var (run, rise, _, _) => rise / run,
        };

        private double Tangent(double s) => (((3d * Third * s) + (2d * Second)) * s) + First;

        private double Curvature(double s) => (6d * Third * s) + (2d * Second);
    }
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
        (double even, double odd) = damping switch {
            < 1d => (Decay: double.Exp(-damping * phase), Turn: double.SinCos(root * phase)) switch {
                var (decay, turn) => (decay * turn.Cos, decay * turn.Sin / root),
            },
            > 1d => (Slow: 0.5d * double.Exp(-phase / (damping + root)), Gap: double.ExpM1(-2d * root * phase)) switch {
                var (slow, gap) => (slow * (2d + gap), -slow * gap / root),
            },
            _ => double.Exp(-phase) switch { var decay => (decay, phase * decay) },
        };
        double remaining = even + ((damping - start) * odd);
        double rate = (start * even) + ((1d - (damping * start)) * odd);
        double left = double.Max(double.Abs(remaining), double.Abs(rate));
        return double.IsFinite(left) && left >= (float)rest ? Some((1d - remaining, rate)) : None;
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
