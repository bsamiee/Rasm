using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FilmGrain(
    [property: Description("Grain contrast in scene light")] float Intensity,
    [property: Description("Grain radius before scaling the three emulsion layers")] ShortSideLength Size,
    [property: Description("0 draws one grain for every channel, 1 its own grain per channel")][property: Range(0f, 1f)] float Chroma,
    int Seed,
    [property: Description("Weight of grain in shadows")] float Shadows,
    [property: Description("Weight of grain in midtones")] float Midtones,
    [property: Description("Weight of grain in highlights")] float Highlights,
    [property: Description("Exposed light over which shadow grain gives way to midtone grain")] float ShadowEdge,
    [property: Description("Exposed light past the shadow edge that midtone grain holds alone")] float MidtoneSpan,
    [property: Description("Exposed light over which midtone grain gives way to highlight grain")] float HighlightSpan,
    [property: Description("Grain scan whose normal scores replace drawn grain")] Option<string> Scan,
    [property: Description("Width a grain scan spans across a picture")] ShortSideLength ScanSpan) : IEffect<FilmGrain>, IDomains<FilmGrain> {
    public static Seq<DomainRule<FilmGrain>> Domains { get; } = [
        DomainRule.Of(static (FilmGrain state) => state.Intensity, static _ => Scale.Percent.Within(0d, 2d) with { Usual = Some((0d, 0.4d)) }),
    ];

    public static FilmGrain Default { get; } = new(
        0.08f, ShortSideLength.Create(PixelExtent.Reference.Share(1d)), 0.35f, 0, 1f, 0.8f, 0.35f, 0.09f, 0.41f, 0.5f, None,
        ShortSideLength.Create(PixelExtent.Reference.Share(PixelExtent.Reference.Width)));

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(1d / 24d)) };

    [Description("Red layer grain radius relative to the stock")]
    public float Red { get; init; } = 0.75f;

    [Description("Green layer grain radius relative to the stock")]
    public float Green { get; init; } = 0.85f;

    [Description("Blue layer grain radius relative to the stock")]
    public float Blue { get; init; } = 1.15f;

    private bool Grainless => Intensity is 0f || this is { Shadows: 0f, Midtones: 0f, Highlights: 0f };

    public EffectNeeds Needs => Grainless ? EffectNeeds.None : Clock.Reseeding with { Images = Scan.ToSeq() };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Grainless ? Option<EffectResult>.None
            : from layers in Fault.Unless(Red is >= 0f and < float.PositiveInfinity && Green is >= 0f and < float.PositiveInfinity && Blue is >= 0f and < float.PositiveInfinity,
                  ImagingReason.Range, (Red, Green, Blue))
              let window = context.Window
              let canvas = window.Map(static region => region.Extent).IfNone(context.Extent)
              let origin = window.Map(static region => new Vector2(region.Origin.X, region.Origin.Y)).IfNone(Vector2.Zero)
              from scores in Scan.Traverse(scan => context.Image(scan).Bind(frame =>
                  GrainNoise.NormalScores(PixelPass.Of(frame.As(new PixelContent.Values())), frame.Extent, ScanSpan.Pixels(canvas)))).As()
              let seed = HashSeed.Of(NoiseSequence.FilmGrain, Seed, Clock.At(context).Period)
              let draws = scores.Map(PixelPass (tile) => context.Field(new ProceduralField.Tiled(tile, Matrix3x2.CreateTranslation(origin), Some(seed))))
              from grained in GrainNoise.Multiplied(
                  input, draws, new Vector3(Red, Green, Blue) * Size, seed, Intensity, Chroma,
                  (Shadows, Midtones, Highlights), (ShadowEdge, MidtoneSpan, HighlightSpan), context.Working, window)
              select Some<EffectResult>(grained);
}

public sealed record SensorNoise(
    [property: Description("Photon noise deviation at middle gray")] float Shot,
    [property: Description("Noise floor deviation that no light level changes")] float Read,
    [property: Description("0 draws one noise for every channel, 1 its own noise per channel")][property: Range(0f, 1f)] float Chroma,
    int Seed) : IEffect<SensorNoise>, IDomains<SensorNoise> {
    public static Seq<DomainRule<SensorNoise>> Domains { get; } = [
        DomainRule.Of(static (SensorNoise state) => state.Shot, static _ => Scale.Free.Within(0d, 1d) with { Usual = Some((0d, 0.2d)) }),
    ];

    public static SensorNoise Default { get; } = new(0.046875f * float.Sqrt(Metering.MiddleGray), 0.0015f, 0.65f, 0);

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    [Description("ISO sensitivity with photon and read noise calibrated at ISO 800")]
    [Range(1, int.MaxValue)]
    public int Iso { get; init; } = 800;

    [Description("Deviation of the readout offset common to one sensor row")]
    public float Row { get; init; }

    public ShortSideLength Size { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1d));
    public Scatter HotPixels { get; init; } = new(ShortSideLength.Create(0.04f), ShortSideLength.Create(PixelExtent.Reference.Share(1d))) { Density = 0f };
    public Option<HotPixelResponse> HotResponse { get; init; }

    private bool Silent => this is { Shot: 0f, Read: 0f, Row: 0f } && HotPixels.IsEmpty;

    public EffectNeeds Needs => Silent ? EffectNeeds.None : HotPixels.Timed(Clock) + Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Silent ? Option<EffectResult>.None
            : from valid in Fault.Unless(Iso > 0, ImagingReason.Range, Iso)
              let sample = Clock.At(context)
              from hot in context.Scattered(input, HotPixels with { Seed = Seed ^ HotPixels.Seed }, NoiseSequence.SensorNoise, sample.Time)
              from pass in GrainNoise.Photon(input, Shot, Read, Chroma, context.Exposure - double.Log2((double)Iso / Default.Iso), context.Working,
                  HashSeed.Of(NoiseSequence.SensorNoise, Seed, sample.Period), Size, Row, hot, HotResponse, context.Window)
              select Some<EffectResult>(pass);
}

public sealed record FilmFlicker(
    [property: Description("Exposure swing in stops")] float Depth = 0.03f,
    [property: Description("Flicker changes per second")] float Rate = 12f,
    int Seed = 0) : IEffect<FilmFlicker>, IDomains<FilmFlicker> {
    public static Seq<DomainRule<FilmFlicker>> Domains { get; } = [
        DomainRule.Of(static (FilmFlicker state) => state.Depth, static _ => Scale.Free with { Usual = Some((0d, 0.5d)) }),
    ];

    public static FilmFlicker Default { get; } = new();

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public Octaves Flutter { get; init; } = NoiseBasis.Perlin.Default.Noise.Octaves;

    public EffectNeeds Needs => Depth is 0f ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Depth is 0f ? Option<EffectResult>.None
            : Some<EffectResult>(new PixelPass.Positional(input, new PositionalOperation.FlickerGain(
                Depth, (float)(Clock.At(context).Held.TotalSeconds * Rate), Flutter, HashSeed.Of(NoiseSequence.FilmFlicker, Seed))));
}

public sealed record DamageMark(
    [property: Description("Chance marks show in each held period")] float Likelihood,
    Hold Hold,
    [property: Description("Share of marks drawn white, the rest dark")] float White) {
    public static DamageMark Default { get; } = new(0f, Hold.Create(NodaTime.Duration.FromSeconds(0.25d)), 0f);

    public FilmMark Marked(NodaTime.Duration time, int seed) => new(Likelihood, White, HashSeed.Of(NoiseSequence.FilmMarks, seed, Hold.At(time).Period));
}

public sealed record FilmSpots(
    DamageMark Mark,
    Scatter Elements,
    [property: Description("0 draws sharp spots, 1 spots that fade from their center")][property: Range(0d, 1d)] float Softness = 0.3f) {
    public static FilmSpots Default { get; } = new(
        DamageMark.Default with { Likelihood = 1f, White = 0.5f },
        new Scatter(ShortSideLength.Create(0.035f), ShortSideLength.Create(0.0012f)) {
            Density = 0.004f, Growth = 0.8f, Brightness = -0.5f, Life = NodaTime.Duration.FromSeconds(1d / 24d),
        });

    public Fin<SpotMarks> Marked(PixelPass input, EffectContext context, NodaTime.Duration time, int seed)
        => context.Scattered(input, Elements with { Seed = Elements.Seed ^ seed }, NoiseSequence.FilmMarks, time,
            period: Elements.Life.Exists(static life => life > NodaTime.Duration.Zero) ? 0u : Mark.Hold.At(time).Period)
            .Map(elements => new SpotMarks(Mark.Marked(time, seed), elements, Softness));
}

public sealed record FilmScratches(
    DamageMark Mark,
    [property: Description("Scratches across the width of a picture")] float Count,
    ShortSideLength Width,
    [property: Description("Scratch changes per second")] float Rate) {
    public static FilmScratches Default { get; } = new(DamageMark.Default with { Likelihood = 1f, White = 0.7f },
        1f, ShortSideLength.Create(PixelExtent.Reference.Share(1.25d)), 1.2f);

    public ShortSideLength Wander { get; init; } = ShortSideLength.Create(0.002f);

    [Description("Duration of one run through the gate")]
    public NodaTime.Duration Run { get; init; } = NodaTime.Duration.FromSeconds(2);

    [Range(0d, 1d)]
    public float Opacity { get; init; } = 0.22f;
}

public sealed record FilmHairs(
    DamageMark Mark,
    [property: Description("Hairs over a picture")] float Count,
    ShortSideLength Width,
    ShortSideLength Length,
    [property: Description("Bend of a hair in hair lengths")] float Curl,
    [property: Description("Hair changes per second")] float Rate) {
    public Octaves CurlOctaves { get; init; } = NoiseBasis.Perlin.Default.Noise.Octaves;

    [Description("Width of the strip at the gate edges that holds hairs, and none places them across the frame")]
    public Option<ShortSideLength> Gate { get; init; }

    public static FilmHairs Default { get; } =
        new(DamageMark.Default, 1f, ShortSideLength.Create(PixelExtent.Reference.Share(2d)), ShortSideLength.Create(PixelExtent.Reference.Share(150d)), 1f, 2.4f);
}

public sealed record FilmWeave([property: Description("Weave changes per second")] float Rate = 3f) {
    [Description("Sideways sway of the gate, and none holds it")] public Option<ShortSideLength> Across { get; init; }
    [Description("Vertical sway of the gate, and none holds it")] public Option<ShortSideLength> Down { get; init; }

    public bool Moves => Across.IsSome || Down.IsSome;
}

public sealed record FilmDamage(FilmSpots Specks, FilmSpots Dirt, FilmSpots Blotches, FilmScratches Scratches, FilmHairs Hairs, FilmWeave Weave, int Seed = 0)
    : IEffect<FilmDamage>, IDomains<FilmDamage> {
    public static Seq<DomainRule<FilmDamage>> Domains { get; } = [
        DomainRule.Of(static (FilmDamage state) => state.Scratches.Mark.Likelihood, static _ => Scale.Percent with { Usual = Some((0d, 1d)) }),
    ];

    public static FilmDamage Default { get; } = new(
        FilmSpots.Default,
        new FilmSpots(DamageMark.Default with { Likelihood = 0.18f }, new Scatter(ShortSideLength.Create(0.09f), ShortSideLength.Create(0.003f)) {
            Seed = 1, Density = 0.012f, Life = NodaTime.Duration.FromSeconds(0.18d), Growth = 1f, Brightness = -1f,
        }),
        new FilmSpots(DamageMark.Default with { Likelihood = 0.05f }, new Scatter(ShortSideLength.Create(0.4f), ShortSideLength.Create(0.02f)) {
            Seed = 2, Density = 0.12f, Life = NodaTime.Duration.FromSeconds(0.6d), Growth = 1f, Brightness = -2f,
        }, 0.85f),
        FilmScratches.Default, FilmHairs.Default, new FilmWeave { Across = ShortSideLength.Create(0.0006f), Down = ShortSideLength.Create(0.0003f) });

    public static FilmDamage GateHair { get; } = Default with {
        Hairs = FilmHairs.Default with { Mark = DamageMark.Default with { Likelihood = 1f }, Gate = ShortSideLength.Create(0.12f), Rate = 0.1f },
    };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Marked => Seq(Specks.Mark, Dirt.Mark, Blotches.Mark, Scratches.Mark, Hairs.Mark).Exists(static mark => mark.Likelihood > 0f);

    public EffectNeeds Needs => Marked ? Clock.Needs + Specks.Elements.Needs + Dirt.Elements.Needs + Blotches.Elements.Needs
        : Weave.Moves ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        NodaTime.Duration time = Clock.At(context).Held;
        PixelExtent extent = context.Window.Map(static window => window.Extent).IfNone(context.Extent);
        return from valid in Fault.Unless(
                   Scratches.Run > NodaTime.Duration.Zero && Scratches.Count is >= 0f and < float.PositiveInfinity && Scratches.Opacity is >= 0f and <= 1f
                   && Hairs.Count is >= 0f and < float.PositiveInfinity && float.IsFinite(Hairs.Curl)
                   && Seq(Specks.Softness, Dirt.Softness, Blotches.Softness).ForAll(static softness => softness is >= 0f and <= 1f)
                   && Seq(Specks.Mark, Dirt.Mark, Blotches.Mark, Scratches.Mark, Hairs.Mark)
                       .ForAll(static mark => mark.Likelihood is >= 0f and <= 1f && mark.White is >= 0f and <= 1f),
                   ImagingReason.Range, (Scratches, Hairs))
               from marks in Marked
                   ? (Specks.Marked(input, context, time, Seed), Dirt.Marked(input, context, time, Seed), Blotches.Marked(input, context, time, Seed))
                       .Apply((specks, dirt, blotches) => Some(new PositionalOperation.DamageMarks(
                           specks, dirt, blotches, Scratches.Mark.Marked(time, Seed), Scratches.Count,
                           (float)Scratches.Width.Pixels(extent), (float)(time.TotalSeconds * Scratches.Rate),
                           (float)Scratches.Wander.Pixels(extent), (float)(time / Scratches.Run), Scratches.Opacity, Hairs.Mark.Marked(time, Seed), Hairs.Count,
                           (float)Hairs.Width.Pixels(extent), (float)Hairs.Length.Pixels(extent), Hairs.Curl,
                           (float)(time.TotalSeconds * Hairs.Rate), Hairs.CurlOctaves, (float)Hairs.Gate.Pixels(extent)) { Window = context.Window }))
                       .As()
                   : Option<PositionalOperation.DamageMarks>.None
               from shake in Weave.Moves
                   ? PoseShake.Validated(Weave.Rate, new Vector2(Weave.Across.Share, Weave.Down.Share) * ((float)extent.ShortSide / context.Extent.ShortSide), 0f, 1f,
                       NoiseBasis.Perlin.Default.Noise.Octaves, HashSeed.Of(NoiseSequence.FilmWeave, Seed))
                       .Map(static shake => Some(shake))
                   : Option<PoseShake>.None
               select shake.Map(EffectResult (held) => new EffectResult.Movement(new CoordinateMap.Shaken(
                   held, (float)time.TotalSeconds, Matrix3x2.Identity, Matrix3x2.Identity, Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp))) {
                   Finish = marks.Map<Func<PixelPass, Fin<PixelPass>>>(static operation => warped => new PixelPass.Positional(warped, operation)),
               }) || marks.Map(EffectResult (operation) => new PixelPass.Positional(input, operation));
    }
}
