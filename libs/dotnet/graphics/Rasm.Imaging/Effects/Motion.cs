using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.IO.Hashing;
using System.Runtime.InteropServices;
using MathNet.Numerics;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Styling;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MotionKey(NodaTime.Duration Time, double Value, [property: Description("Pace of the way to this value from the one before it")] Easing Toward);

public closed record MotionCurve {
    public sealed record Keys(Seq<MotionKey> Points) : MotionCurve;

    public sealed record Wander(
        [property: Description("Share of the value it strays by")] double Reach, [property: Description("Turns of direction per second")] double Rate, int Seed = 0) : MotionCurve {
        public static Wander Default { get; } = new(0.25d, 1d);
    }

    public sealed record Pulse(
        [property: Description("Share of the value it swings by")] double Reach,
        [property: Description("Swings per second")] double Rate,
        [property: Description("Start of the first swing in turns")] double Phase = 0d) : MotionCurve {
        public static Pulse Default { get; } = new(0.25d, 1d);
    }

    public sealed record Bursts(
        [property: Description("Events per second, the value 0 between them")]
        [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Rate, NodaTime.Duration Length, int Seed = 0)
        : MotionCurve {
        public static Bursts Default { get; } = new(2d, NodaTime.Duration.FromMilliseconds(120));
    }

    public double At(double value, NodaTime.Duration time)
        => this switch {
            Keys { Points: var keys } => Eased(keys, time, value),
            Wander { Reach: var reach, Rate: var rate, Seed: var seed } => value * (1d + reach * Wandered(time.TotalSeconds * rate, seed)),
            Pulse { Reach: var reach, Rate: var rate, Phase: var phase } => value * (1d + reach * double.SinPi(2d * (time.TotalSeconds * rate + phase))),
            Bursts { Rate: var rate, Length: var length, Seed: var seed } => Bursting(time.TotalSeconds * rate, length.TotalSeconds * rate, seed) ? value : 0d,
        };

    private static double Eased(Seq<MotionKey> keys, NodaTime.Duration time, double value) {
        (Option<MotionKey> prior, Option<MotionKey> next) = keys.Fold(
            (Prior: Option<MotionKey>.None, Next: Option<MotionKey>.None),
            (ends, key) => (key.Time <= time) switch {
                true when !ends.Prior.Exists(held => held.Time > key.Time) => (Some(key), ends.Next),
                false when !ends.Next.Exists(held => held.Time <= key.Time) => (ends.Prior, Some(key)),
                _ => ends,
            });
        Option<double> between =
            from start in prior
            from end in next
            from eased in end.Toward.At(Fraction.Clamped((float)((time - start.Time) / (end.Time - start.Time))))
            select double.Lerp(start.Value, end.Value, eased.Progress);
        return (between || (prior || next).Map(static key => key.Value)).IfNone(value);
    }

    private static double Wandered(double at, int seed)
        => double.Lerp(2d * Draw(at, seed) - 1d, 2d * Draw(at + 1d, seed) - 1d, Polynomial.Evaluate(at - double.Floor(at), [0d, 0d, 0d, 10d, -15d, 6d]));

    private static bool Bursting(double at, double length, int seed)
        => at - double.Floor(at) - (double.Floor(at) is 0d ? 0d : Draw(at, seed) * double.Max(1d - length, 0d)) is >= 0d and var elapsed && elapsed < length;

    private static double Draw(double at, int seed) => XxHash32.HashToUInt32(MemoryMarshal.AsBytes([(long)double.Floor(at)]), seed) / (double)uint.MaxValue;
}

public sealed record Motion(Key Setting, MotionCurve Curve) {
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public static Seq<(Key Setting, string Name)> Settings<T>(T state) where T : notnull => StateShape.Of(state.GetType()).Read(new Offered<T>(state));

    internal Fin<T> Moved<T>(T state, EffectContext context) where T : notnull => Moved(state, Clock.At(context).Held);

    internal Fin<T> Moved<T>(T state, NodaTime.Duration time) where T : notnull => StateShape.Of(state.GetType()).Read(new Mover<T>(state, this, time));

    private sealed record Offered<T>(T State) : IShapeReader<Seq<(Key Setting, string Name)>> where T : notnull {
        public Seq<(Key Setting, string Name)> Read<TCase>() where TCase : notnull
            => State is TCase held
                ? Property.Derived<TCase>().Filter(property => property.Changed(held, static value => value).Exists(static changed => changed.IsSucc))
                    .Map(static property => (property.Key, property.Name))
                : [];
    }

    private sealed record Mover<T>(T State, Motion Motion, NodaTime.Duration Time) : IShapeReader<Fin<T>> where T : notnull {
        public Fin<T> Read<TCase>() where TCase : notnull
            => from held in State is TCase typed ? Fin.Succ(typed) : Fault.Of(ImagingReason.Mismatch, typeof(TCase))
               from setting in Property.Derived<TCase>().Find(property => property.Key == Motion.Setting).ToFin(Fault.Of(ImagingReason.Missing, Motion.Setting.Identifier))
               from changed in setting.Changed(held, value => Motion.Curve.At(value, Time)).ToFin(Fault.Of(ImagingReason.Unsupported, Motion.Setting.Identifier))
               from moved in changed
               from next in moved is T own ? Fin.Succ(own) : Fault.Of(ImagingReason.Mismatch, typeof(T))
               select next;
    }
}
