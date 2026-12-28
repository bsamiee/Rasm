using Rasm.Editing;
using Rasm.Editing.Values;

namespace Rasm.Skia.Motion;

// --- [TYPES] ---------------------------------------------------------------------------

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
