using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;

namespace Rasm.Skia.Styling;

// --- [MODELS] --------------------------------------------------------------------------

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
            less: static timing => {
                TimingCurve fade = timing.Fade.Reduced();
                return timing with {
                    Tone = timing.Tone.Reduced(),
                    Fade = fade,
                    Move = fade,
                    Hue = timing.Hue.Reduced(),
                    Throw = fade,
                    Roles = timing.Roles.Map(curve => curve.Animates ? fade : s_cut),
                };
            },
            none: static timing => timing with {
                Tone = s_cut,
                Fade = s_cut,
                Move = s_cut,
                Hue = s_cut,
                Throw = s_cut,
                Roles = timing.Roles.Map(static _ => s_cut),
            });
}

public sealed record MotionSample<T>(Key Target, T Value, NodaTime.Duration Elapsed, double Velocity) where T : notnull;

public sealed record MotionCycle {
    private MotionCycle(NodaTime.Duration period, int repetitions) => (Period, Repetitions) = (period, repetitions);

    public NodaTime.Duration Period { get; }
    public int Repetitions { get; }
    public Easing Easing { get; init; } = Easing.Linear;
    public Fraction Phase { get; init; }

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
    internal double Damping => _value >= 0f ? 1d - _value : 1d / (1d + _value);

    [MethodShape]
    public static Fin<Bounce> Validated(float value) => TryCreate(value, out Bounce bounce, out Fault<SkiaReason>? fault) ? bounce : fault;

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float value) => validationError = value is > -1f and < 1f ? null : Fault.Of(SkiaReason.Range, value);
}

public closed record Entrance {
    public sealed record Cut : Entrance;

    public sealed record Fade : Entrance;

    public sealed record Slide(Side From) : Entrance;

    public sealed record Grow(Key Out) : Entrance;
}

public closed record TimingCurve {

    // --- [CASES]

    private static readonly Factor s_atRest = new(0.001f);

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

    // --- [SAMPLING]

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

[ComplexValueObject]
[ValidationError<Fault<SkiaReason>>]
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
    public static Fin<Easing> Validated(double x1, double y1, double x2, double y2) => TryCreate(x1, y1, x2, y2, out Easing? made, out Fault<SkiaReason>? fault) ? made : fault;

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref double x1, ref double y1, ref double x2, ref double y2)
        => validationError = x1 is >= 0d and <= 1d && x2 is >= 0d and <= 1d && double.IsFinite(y1) && double.IsFinite(y2)
            ? null : Fault.Of(SkiaReason.Range, (x1, y1, x2, y2));

    public Option<(double Progress, double Slope)> At(Fraction time) => At((double)(float)time);

    internal Option<(double Progress, double Slope)> At(double time) {
        bool reversed = time > 0.5d;
        (double x1, double x2, double y1, double y2, double elapsed) = reversed ? (1d - X2, 1d - X1, 1d - Y2, 1d - Y1, 1d - time) : (X1, X2, Y1, Y2, time);
        return (elapsed, x1.CompareTo(y1), x2.CompareTo(y2)) switch {
            (_, 0, 0) => Some((time, 1d)),
            (0d, _, _) => Some((time, AtStart(x1, x2, y1, y2))),
            _ => Parameter().Map(Sample),
        };

        Option<double> Parameter() => (x1, x2) switch {
            (0d, 0d) => Some(double.Cbrt(elapsed)),
            (1d, 0d) when double.Cbrt(1d - 2d * elapsed) is var mirror => Some(elapsed / (1d + mirror + mirror * mirror)),
            _ => Brent.TryFindRoot(Residual, 0d, 1d, Precision.DoublePrecision * elapsed, maxIterations: 200, out double root)
                || Bisection.TryFindRoot(Residual, 0d, 1d, Precision.DoublePrecision * elapsed, maxIterations: 200, out root) ? Some(root) : None,
        };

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
