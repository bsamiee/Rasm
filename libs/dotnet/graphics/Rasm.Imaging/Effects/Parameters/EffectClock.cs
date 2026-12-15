namespace Rasm.Imaging.Effects.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

public enum NoiseStream : uint {
    FilmGrain,
    SensorNoise,
    VideoSync,
    Glitch,
    Mosaic,
    GlyphCells,
    FilmMarks,
    FilmFlicker,
    WaveWarp,
    Turbulence,
    Glass,
    CameraShake,
    NoiseTexture,
    Fog,
    Starfield,
    ParticleField,
    Shapes,
    Lightning,
    Grid,
    LensFlare,
    LightRays,
    StarGlare,
    FilmWeave,
    VideoNoise,
    VideoSnow,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectClock(NodaTime.Duration Clock, float Pace) {
    public static EffectClock Default { get; } = new(NodaTime.Duration.Zero, Pace: 1f);

    public NodaTime.Duration Wrap { get; init; } = NodaTime.Duration.FromSeconds(1 << 14);

    public EffectNeeds Needs => new() { Time = Pace is not 0f };

    public NodaTime.Duration At(EffectContext context)
        => NodaTime.Duration.FromNanoseconds(
            (Clock + context.Time.Map(time => time * Pace).IfNone(NodaTime.Duration.Zero)).ToInt128Nanoseconds() % Wrap.ToInt128Nanoseconds());
}

[ValueObject<NodaTime.Duration>(SkipIParsable = true, AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None, MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Hold {
    private static readonly NodaTime.Duration s_shortest = NodaTime.Duration.FromMilliseconds(1);
    private static readonly NodaTime.Duration s_longest = NodaTime.Duration.FromSeconds(8);

    public static Hold MinValue { get; } = new(s_shortest);

    public uint Period(NodaTime.Duration clock) => uint.CreateTruncating(Periods(clock));

    public NodaTime.Duration Held(NodaTime.Duration clock) => NodaTime.Duration.FromNanoseconds(_value.ToInt128Nanoseconds() * Periods(clock));

    private Int128 Periods(NodaTime.Duration clock) {
        (Int128 period, Int128 remainder) = Int128.DivRem(clock.ToInt128Nanoseconds(), _value.ToInt128Nanoseconds());
        return remainder < 0 ? period - 1 : period;
    }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref NodaTime.Duration value)
        => validationError = value >= s_shortest && value <= s_longest ? null : Fault.Of(ImagingReason.Range, value);
}
