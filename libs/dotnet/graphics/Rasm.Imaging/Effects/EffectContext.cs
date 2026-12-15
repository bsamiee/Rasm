using System.Numerics;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.UI.Editing.Values;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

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

public sealed record EffectContext(PixelExtent Extent, Gamut Working, DisplayDevice Display) {

    // --- [FACTS]

    private static readonly Func<int, GaussLegendreRule> s_rules = memoUnsafe(static (int count) => new GaussLegendreRule(0d, 1d, count));

    public Transfer Signal { get; init; } = new Transfer.Linear();
    public Option<OutputDepth> Depth { get; init; }
    public double Exposure { get; init; }
    public Option<Camera> Camera { get; init; }
    public Option<SceneLights> Lights { get; init; }
    public Option<NodaTime.Duration> Time { get; init; }
    public HashMap<GuideRole, PixelPass> Guides { get; init; }
    public HashMap<string, PixelFrame> Images { get; init; }
    public HashMap<string, ColorTransform> Luts { get; init; }
    public int Samples { get; init; } = 32;
    public bool Rendering { get; init; }

    public bool Formed => Signal is not Transfer.Linear;
    public ColorEncoding Encoding => new(Working, Signal);
    public GaussLegendreRule Integration => s_rules(Samples);

    // --- [READS]

    public Option<PixelPass> Guide(GuideRole role) => Guides.Find(role);

    public Fin<PixelFrame> Image(string path) => Images.Find(path).ToFin(Fault.Of(ImagingReason.Missing, path));

    public Fin<ColorTransform> Lut(string path) => Luts.Find(path).ToFin(Fault.Of(ImagingReason.Missing, path));

    public Fin<Vector4> Light(Guid light) => Lights.Bind(held => held.Lights.Find(light)).ToFin(Fault.Of(ImagingReason.Missing, light));

    // --- [DISPLAYS]

    public EffectContext Shown(DisplayDevice display) => this with { Display = display, Working = display.Encoding.Gamut, Signal = display.Encoding.Transfer };

    // --- [COLORS]

    public SignalLight Encoded(Unicolour color) => new(Working.Linear(color), Signal.Encode);

    public Fin<RampTable> Ramp(ColorRamp ramp) => RampTable.Of(ramp, Working, RampSampling.Endpoint);

    public Fin<PixelPass> Table(Seq<Unicolour> colors)
        => PixelPass.Table([.. colors.Map(Working.Linear)]).Map(straight => new PixelPass.Point(straight.Opaque, Signal.Encode).WithAlpha(straight));

    public Fin<PixelPass> Associated(ImmutableArray<Vector4> lights)
        => PixelFrame.Row(lights.AsSpan(), new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(Working, new Transfer.Linear())))
            .Map(PixelPass (row) => new PixelPass.Point(PixelPass.Of(row), Signal.Encode));
}

public sealed record SceneLights(Option<Vector4> Sun, HashMap<Guid, Vector4> Lights);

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
