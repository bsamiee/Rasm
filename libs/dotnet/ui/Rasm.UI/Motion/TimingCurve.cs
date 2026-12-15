using Rasm.UI.Editing.Values;

namespace Rasm.UI.Motion;

// --- [MODELS] --------------------------------------------------------------------------

public closed record TimingCurve {

    // --- [SAMPLING]

    internal static readonly Factor AtRest = new(0.001f);

    internal bool Animates => this is not Instant;

    internal abstract Option<(double Progress, double Rate)> At(NodaTime.Duration elapsed);

    internal virtual bool Settled(NodaTime.Duration elapsed) => At(elapsed).IsNone;

    internal virtual TimingCurve WithVelocity(double velocity) => this;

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

    public sealed record Spring(NodaTime.Duration Response) : TimingCurve {
        public float Bounce { get; init; }
        public Factor Rest { get; init; } = AtRest;
        public double Initial { get; init; }

        private double Damping
            => Bounce switch {
                >= 0f => 1d - Bounce,
                > -1f => 1d / (1d + Bounce),
                _ => double.PositiveInfinity,
            };

        private double Frequency => double.Tau / Response.TotalSeconds;

        internal override Option<(double Progress, double Rate)> At(NodaTime.Duration elapsed)
            => Response > NodaTime.Duration.Zero && elapsed >= NodaTime.Duration.Zero
                ? Oscillated(Damping, double.Tau * (elapsed / Response), Initial / Frequency, Rest).Map(moved => (moved.Progress, Frequency * moved.Rate))
                : None;

        internal override TimingCurve WithVelocity(double velocity) => this with { Initial = double.IsFinite(velocity) ? velocity : 0d };
    }

    public sealed record Decay(NodaTime.Duration HalfLife) : TimingCurve {
        private readonly Option<double> _initial;

        public Factor Rest { get; init; } = AtRest;

        public double Initial {
            get => _initial.IfNone(() => TimeConstant > NodaTime.Duration.Zero ? 1d / TimeConstant.TotalSeconds : 0d);
            init => _initial = value;
        }

        private NodaTime.Duration TimeConstant => HalfLife / double.Log(2d);

        internal override Option<(double Progress, double Rate)> At(NodaTime.Duration elapsed)
            => TimeConstant > NodaTime.Duration.Zero && elapsed >= NodaTime.Duration.Zero
                ? Oscillated(1d, elapsed / TimeConstant, Initial * TimeConstant.TotalSeconds, Rest).Map(moved => (moved.Progress, moved.Rate / TimeConstant.TotalSeconds))
                : None;

        internal override TimingCurve WithVelocity(double velocity) => this with { Initial = double.IsFinite(velocity) ? velocity : 0d };
    }
}
