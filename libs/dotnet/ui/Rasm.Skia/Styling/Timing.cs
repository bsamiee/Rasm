using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Layout;

namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Timing {
    private static readonly TimingCurve s_cut = new TimingCurve.Instant();

    public TimingCurve Tone { get; init; } = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(140), Easing.EaseOut);
    public TimingCurve Fade { get; init; } = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(220), Easing.EaseOut);
    public TimingCurve Move { get; init; } = new TimingCurve.Spring(NodaTime.Duration.FromMilliseconds(360)) { Bounce = Bounce.Create(0.1f) };
    public TimingCurve Hue { get; init; } = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(600), Easing.EaseInOut);
    public TimingCurve Throw { get; init; } = new TimingCurve.Decay(NodaTime.Duration.FromMilliseconds(320));
    public HashMap<StyleRole, TimingCurve> Roles { get; init; }

    public Option<TimingCurve> For(StyleRole role) => role.Lineage.Choose(Roles.Find).Head;

    public TimingCurve For(StyleRole role, TimingCurve fallback) => For(role).IfNone(fallback);

    public Timing At(MotionLevel level)
        => level.Switch(
            this,
            full: static timing => timing,
            less: static timing => timing.Reduced(timing.Tone.Reduced(), timing.Fade.Reduced(), timing.Hue.Reduced()),
            none: static timing => timing.Reduced(s_cut, s_cut, s_cut));

    private Timing Reduced(TimingCurve tone, TimingCurve fade, TimingCurve hue)
        => this with { Tone = tone, Fade = fade, Move = fade, Hue = hue, Throw = fade, Roles = Roles.Map(curve => curve.Animates ? fade : s_cut) };
}

public sealed record MotionSample<T>(Key Target, T Value, NodaTime.Duration Elapsed, double Velocity) where T : notnull;

public sealed record MotionCycle {
    public NodaTime.Duration Period { get; }
    public int Repetitions { get; }
    public Easing Easing { get; init; } = Easing.Linear;
    public Fraction Phase { get; init; }

    private MotionCycle(NodaTime.Duration period, int repetitions) => (Period, Repetitions) = (period, repetitions);

    public static Fin<MotionCycle> Validated(NodaTime.Duration period, int repetitions)
        => Fault.Unless(period > NodaTime.Duration.Zero && repetitions > 0, SkiaReason.Range, (period, repetitions))
            .Map(_ => new MotionCycle(period, repetitions));

    public Option<Fraction> At(NodaTime.Duration elapsed) {
        Int128 period = Period.ToInt128Nanoseconds();
        Int128 passed = elapsed.ToInt128Nanoseconds();
        double offset = (float)Phase % 1d;
        double share = (double)(passed % period) / (double)period;
        return passed >= 0 && passed < period * Repetitions
            ? Easing.At(offset > 0d && share >= 1d - offset ? share - (1d - offset) : double.Min(double.BitDecrement(1d), share + offset))
                .Map(static sample => Fraction.Clamped((float)sample.Progress))
            : None;
    }
}

[SmartEnum<int>]
public sealed partial class MotionLevel {
    public static readonly MotionLevel Full = new(2);
    public static readonly MotionLevel Less = new(1);
    public static readonly MotionLevel None = new(0);

    internal MotionLevel Lower(MotionLevel other) => Get(int.Min(Key, other.Key));
}

[ValueObject<float>(AllowDefaultStructs = true, DefaultInstancePropertyName = nameof(Critical))]
[ValidationError<Fault<SkiaReason>>]
public readonly partial struct Bounce {
    [MethodShape]
    public static Fin<Bounce> Validated(float value) => TryCreate(value, out Bounce bounce, out Fault<SkiaReason>? fault) ? bounce : fault;

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float value) => validationError = value is > -1f and < 1f ? null : Fault.Of(SkiaReason.Range, value);

    internal double Damping => _value >= 0f ? 1d - _value : 1d / (1d + _value);
}

public closed record Entrance {
    public sealed record Cut : Entrance;

    public sealed record Fade : Entrance;

    public sealed record Slide(Side From) : Entrance;

    public sealed record Grow(Key Out) : Entrance;
}

public closed record TimingCurve {
    public sealed record Instant : TimingCurve;

    public sealed record Eased(NodaTime.Duration Length, Easing Easing) : TimingCurve {
        public Option<double> Initial { get; init; }
    }

    public sealed record Spring(NodaTime.Duration Response) : TimingCurve {
        public Bounce Bounce { get; init; }
        public Factor Rest { get; init; } = s_atRest;
        public double Initial { get; init; }
    }

    public sealed record Decay(NodaTime.Duration HalfLife) : TimingCurve {
        private readonly Option<double> _initial;

        public Factor Rest { get; init; } = s_atRest;

        public double Initial {
            get => _initial.IfNone(() => Rate is > 0d and < double.PositiveInfinity and var rate ? rate : 0d);
            init => _initial = value;
        }

        internal double Rate => double.Log(2d) / HalfLife.TotalSeconds;
    }

    private static readonly Factor s_atRest = Factor.Create(0.001f);

    public bool Animates => Duration > NodaTime.Duration.Zero;

    private NodaTime.Duration Duration
        => this switch {
            Instant => NodaTime.Duration.Zero,
            Eased eased => eased.Length,
            Spring spring => spring.Response,
            Decay decay => decay.HalfLife,
        };

    public Option<(double Progress, double Rate)> At(NodaTime.Duration elapsed)
        => this switch {
            Eased eased when !Settled(elapsed) =>
                from sampled in eased.Easing.At(elapsed / eased.Length)
                let seconds = eased.Length.TotalSeconds
                let carried = eased.Initial.Bind(rate => eased.Easing.At(0d).Map(start => rate * seconds - start.Slope)).Filter(double.IsFinite).IfNone(0d)
                let spent = elapsed / eased.Length * double.Max(1d, double.Abs(carried))
                let left = double.Max(0d, 1d - spent)
                select (sampled.Progress + carried * (elapsed / eased.Length) * left * left * left,
                    (sampled.Slope + carried * left * left * (1d - 4d * spent)) / seconds),
            Spring spring => Moved(spring.Bounce.Damping, double.Tau / spring.Response.TotalSeconds, elapsed, spring.Initial, spring.Rest),
            Decay decay => Moved(1d, decay.Rate, elapsed, decay.Initial, decay.Rest),
            Instant or Eased => None,
        };

    public bool Settled(NodaTime.Duration elapsed)
        => this is Eased eased ? elapsed < NodaTime.Duration.Zero || elapsed >= eased.Length : At(elapsed).IsNone;

    internal TimingCurve Reduced()
        => this switch {
            Instant => this,
            Eased { Easing: { Y1: >= 0d and <= 1d, Y2: >= 0d and <= 1d } } eased => eased with { Initial = None },
            Eased or Spring or Decay => new Eased(Duration, Easing.EaseOut),
        };

    public TimingCurve WithVelocity(double velocity)
        => (this, double.IsFinite(velocity) ? velocity : 0d) switch {
            (Spring spring, var initial) => spring with { Initial = initial },
            (Decay decay, var initial) => decay with { Initial = initial },
            (Eased eased, var initial) => eased with { Initial = Some(initial).Filter(static rate => rate is not 0d) },
            (Instant, _) => this,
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
           let trig = damping < 1d ? double.SinCos(angle) : default
           let half = (damping > 1d, angle < 1d) switch {
               (true, true) => decay * double.Exp(-angle) * double.Sinh(angle),
               (true, false) => 0.5d * decay * (1d - double.Exp(-2d * angle)),
               (false, _) => 0d,
           }
           let parts = damping switch {
               < 1d => (Even: decay * trig.Cos, Odd: decay * trig.Sin / root),
               > 1d => (Even: decay - half, Odd: half / root),
               _ => (Even: decay, Odd: phase * decay),
           }
           let remaining = parts.Even + (damping - start) * parts.Odd
           let moving = start * parts.Even + (1d - damping * start) * parts.Odd
           let left = double.Hypot(remaining, moving)
           where double.IsFinite(left) && left >= (float)rest
           select (1d - remaining, rate * moving);
}
