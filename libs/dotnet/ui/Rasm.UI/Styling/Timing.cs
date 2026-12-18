using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using SuperLinq;

namespace Rasm.UI.Styling;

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
            less: static timing => timing with {
                Move = timing.Fade,
                Throw = timing.Fade,
                Roles = timing.Roles.Map(curve => curve.Animates ? timing.Fade : curve),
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
        => Fault.Unless(period > NodaTime.Duration.Zero && repetitions > 0, UIReason.Range, (period, repetitions))
            .Map(_ => new MotionCycle(period, repetitions));

    public Option<Fraction> At(NodaTime.Duration elapsed) {
        double cycles = elapsed / Period;
        return cycles >= 0d && cycles < Repetitions
            ? Easing.At(Fraction.Clamped((float)((cycles + (float)Phase) % 1d))).Map(static sample => Fraction.Clamped((float)sample.Progress))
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
[ValidationError<Fault<UIReason>>]
public readonly partial struct Bounce {
    internal double Damping => _value >= 0f ? 1d - _value : 1d / (1d + _value);

    [MethodShape]
    public static Fin<Bounce> Validated(float value) => TryCreate(value, out Bounce bounce, out Fault<UIReason>? fault) ? bounce : fault;

    static partial void ValidateFactoryArguments(ref Fault<UIReason>? validationError, ref float value) => validationError = value is > -1f and < 1f ? null : Fault.Of(UIReason.Range, value);
}

public closed record Entrance {
    public sealed record Cut : Entrance;

    public sealed record Fade : Entrance;

    public sealed record Slide(Side From) : Entrance;

    public sealed record Grow(Key Out) : Entrance;
}

public closed record TimingCurve {

    // --- [CASES]

    internal static readonly Factor s_atRest = new(0.001f);

    public sealed record Instant : TimingCurve;

    public sealed record Eased(NodaTime.Duration Length, Easing Easing) : TimingCurve;

    public sealed record Spring(NodaTime.Duration Response) : TimingCurve {
        public Bounce Bounce { get; init; }
        public Factor Rest { get; init; } = s_atRest;
        public double Initial { get; init; }
    }

    public sealed record Decay(NodaTime.Duration HalfLife) : TimingCurve {
        private readonly Option<double> _initial;

        public Factor Rest { get; init; } = s_atRest;

        public double Initial {
            get
                => _initial.IfNone(() => Rate switch {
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
            Spring spring => Moved(spring.Bounce.Damping, double.Tau / spring.Response.TotalSeconds, elapsed, spring.Initial, spring.Rest),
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
           let left = double.Max(double.Abs(remaining), double.Abs(moving))
           where double.IsFinite(left) && left >= (float)rest
           select (1d - remaining, rate * moving);
}

[ComplexValueObject]
[ValidationError<Fault<UIReason>>]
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
    public static Fin<Easing> Validated(double x1, double y1, double x2, double y2) => TryCreate(x1, y1, x2, y2, out Easing? made, out Fault<UIReason>? fault) ? made : fault;

    static partial void ValidateFactoryArguments(ref Fault<UIReason>? validationError, ref double x1, ref double y1, ref double x2, ref double y2)
        => validationError = x1 is >= 0d and <= 1d && x2 is >= 0d and <= 1d && double.IsFinite(y1) && double.IsFinite(y2)
            ? null : Fault.Of(UIReason.Range, (x1, y1, x2, y2));

    [IgnoreMember]
    private (Polynomial Across, Polynomial Up)[] Orders
        => field ??= [.. SuperEnumerable.Generate((Across: Cubic(X1, X2), Up: Cubic(Y1, Y2)), static held => (held.Across.Differentiate(), held.Up.Differentiate())).Take(4)];

    public Option<(double Progress, double Slope)> At(Fraction time)
        => ((double)(float)time, Orders[0]) switch {
            ( <= 0d, var (across, up)) when across.Equals(up) => Some((0d, 1d)),
            ( >= 1d, var (across, up)) when across.Equals(up) => Some((1d, 1d)),
            (var at, var (across, up)) when across.Equals(up) => Some((at, 1d)),
            ( <= 0d, _) => Some((0d, Slope(0d))),
            ( >= 1d, _) => Some((1d, Slope(1d))),
            (var at, var (across, up)) => Invert(across, at) switch {
                var s => Some((up.Evaluate(s), Slope(s))),
            },
        };

    private static double Invert(Polynomial across, double target)
        => Brent.TryFindRoot(s => across.Evaluate(s) - target, 0d, 1d, Precision.DoublePrecision, maxIterations: 100, out double root)
            && double.Abs(across.Evaluate(root) - target) <= 1e-12
            ? root
            : Bisect(across, target);

    private static double Bisect(Polynomial across, double target) {
        double low = 0d;
        double high = 1d;
        for (int i = 0; i < 64; i++) {
            double mid = 0.5d * (low + high);
            if (across.Evaluate(mid) < target) low = mid;
            else high = mid;
        }
        return 0.5d * (low + high);
    }

    private double Slope(double s) {
        foreach ((Polynomial across, Polynomial up) in Orders.Skip(1)) {
            double run = across.Evaluate(s);
            double rise = up.Evaluate(s);
            if (double.Abs(run) > 1e-12 || double.Abs(rise) > 1e-12)
                return double.Abs(run) <= 1e-12 ? double.CopySign(double.PositiveInfinity, rise) : rise / run;
        }
        return 0d;
    }

    private static Polynomial Cubic(double first, double second) => new(0d, 3d * first, 3d * (second - 2d * first), 1d + 3d * (first - second));
}
