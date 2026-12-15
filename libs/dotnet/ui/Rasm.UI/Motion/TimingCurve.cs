using Rasm.UI.Editing.Values;

namespace Rasm.UI.Motion;

// --- [MODELS] --------------------------------------------------------------------------

public closed record TimingCurve {

    // --- [CASES]

    internal static readonly Factor AtRest = new(0.001f);

    public sealed record Instant : TimingCurve;

    public sealed record Eased(NodaTime.Duration Length, Easing Easing) : TimingCurve;

    public sealed record Spring(NodaTime.Duration Response) : TimingCurve {
        public float Bounce { get; init; }
        public Factor Rest { get; init; } = AtRest;
        public double Initial { get; init; }
    }

    public sealed record Decay(NodaTime.Duration HalfLife) : TimingCurve {
        private readonly Option<double> _initial;

        public Factor Rest { get; init; } = AtRest;

        public double Initial {
            get => _initial.IfNone(() => Rate switch {
                var rate when rate is > 0d and < double.PositiveInfinity => rate,
                _ => 0d,
            });
            init => _initial = value;
        }

        internal double Rate => double.Log(2d) / HalfLife.TotalSeconds;
    }

    // --- [SAMPLING]

    internal bool Animates => this is not Instant;

    internal Option<(double Progress, double Rate)> At(NodaTime.Duration elapsed)
        => this switch {
            Eased eased when !Settled(elapsed) => Fraction.Validated((float)(elapsed / eased.Length)).ToOption()
                .Bind(eased.Easing.At)
                .Map(sampled => (sampled.Progress, sampled.Slope / eased.Length.TotalSeconds)),
            Spring spring => Moved(
                spring.Bounce switch {
                    >= 0f => 1d - spring.Bounce,
                    > -1f => 1d / (1d + spring.Bounce),
                    _ => double.PositiveInfinity,
                },
                double.Tau / spring.Response.TotalSeconds,
                elapsed,
                spring.Initial,
                spring.Rest),
            Decay decay => Moved(1d, decay.Rate, elapsed, decay.Initial, decay.Rest),
            Instant or Eased => None,
        };

    internal bool Settled(NodaTime.Duration elapsed)
        => this switch {
            Eased { Length: var length } => elapsed < NodaTime.Duration.Zero || elapsed >= length,
            Instant or Spring or Decay => At(elapsed).IsNone,
        };

    internal TimingCurve WithVelocity(double velocity)
        => (this, double.IsFinite(velocity) ? velocity : 0d) switch {
            (Spring spring, var initial) => spring with { Initial = initial },
            (Decay decay, var initial) => decay with { Initial = initial },
            (Instant or Eased, _) => this,
        };

    private static Option<(double Progress, double Rate)> Moved(double damping, double rate, NodaTime.Duration elapsed, double initial, Factor rest)
        => from start in (rate, elapsed >= NodaTime.Duration.Zero) switch {
            ( > 0d and < double.PositiveInfinity, true) => Some(initial / rate),
            _ => None,
        }
           let phase = rate * elapsed.TotalSeconds
           let root = double.Sqrt(double.Abs((1d - damping) * (1d + damping)))
           let angle = root * phase
           let decay = double.Exp(-phase * (damping > 1d ? 1d / (damping + root) : damping))
           let ratio = double.Tanh(angle)
           let parts = damping switch {
               < 1d => (Even: decay * double.Cos(angle), Odd: decay * double.Sin(angle) / root),
               > 1d => (Even: decay / (1d + ratio), Odd: decay / (1d + ratio) * ratio / root),
               _ => (Even: decay, Odd: phase * decay),
           }
           let remaining = parts.Even + (damping - start) * parts.Odd
           let moving = start * parts.Even + (1d - damping * start) * parts.Odd
           let left = double.Max(double.Abs(remaining), double.Abs(moving))
           where double.IsFinite(left) && left >= (float)rest
           select (1d - remaining, rate * moving);
}
