namespace Rasm.Imaging.Effects.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectClock(NodaTime.Duration Clock, float Pace) {
    public static EffectClock Default { get; } = new(NodaTime.Duration.Zero, Pace: 1f);

    public NodaTime.Duration Wrap { get; init; } = NodaTime.Duration.FromSeconds(1 << 14);

    public EffectNeeds Needs => new() { Time = Pace is not 0f };

    public NodaTime.Duration At(EffectContext context)
        => NodaTime.Duration.FromNanoseconds(
            (Clock + context.Time.Map(time => time * Pace).IfNone(NodaTime.Duration.Zero)).ToInt128Nanoseconds() % Wrap.ToInt128Nanoseconds());
}
