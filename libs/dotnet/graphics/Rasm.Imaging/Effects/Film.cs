using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FilmGrain(
    [property: Description("Deviation of the grain each light is multiplied by")] float Intensity,
    [property: Description("Deviation of the blur that sizes drawn grain")] ShortSideLength Size,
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
        DomainRule.Of(static (FilmGrain state) => state.Intensity, static _ => Scale.Free.Within(0d, 2d) with { Usual = Some((0d, 0.4d)) }),
    ];

    public static FilmGrain Default { get; } = new(
        0.08f, ShortSideLength.Create(PixelExtent.Reference.Share(1d)), 0.35f, 0, 1f, 0.8f, 0.35f, 0.09f, 0.41f, 0.5f, None, ShortSideLength.Create(PixelExtent.Reference.Share(PixelExtent.Reference.Width)));

    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;

    private bool Grainless => Intensity is 0f || this is { Shadows: 0f, Midtones: 0f, Highlights: 0f };

    public EffectNeeds Needs => Grainless ? EffectNeeds.None : Clock.Needs with { Images = Scan.ToSeq() };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Grainless ? Option<EffectResult>.None
            : from scores in Scan.Traverse(scan => context.Image(scan).Bind(frame =>
                  GrainNoise.NormalScores(PixelPass.Of(frame.As(new PixelContent.Values())), frame.Extent, ScanSpan.Pixels(context.Extent)))).As()
              let seed = HashSeed.Of(NoiseSequence.FilmGrain, Seed, Hold.Period(Clock.At(context)))
              let draw = scores
                  .Map<(ProceduralField Field, double Sigma)>(tile => (new ProceduralField.Tiled(tile, Matrix3x2.Identity, Some(seed)), 0d))
                  .IfNone(() => (new ProceduralField.Normals(seed, None), Size.Pixels(context.Extent)))
              from grained in GrainNoise.Multiplied(
                  input, new PixelPass.Generated(context.Extent, draw.Field), draw.Sigma, Intensity, Chroma,
                  new GrainBands(Shadows, Midtones, Highlights, ShadowEdge, MidtoneSpan, HighlightSpan, (float)context.Exposure), context.Working)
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

    public static SensorNoise Default { get; } = new(0.046875f * float.Sqrt(Metering.MiddleGray), 0f, 0f, 0);

    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;

    private bool Silent => this is { Shot: 0f, Read: 0f };

    public EffectNeeds Needs => Silent ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Silent ? Option<EffectResult>.None
            : GrainNoise.Photon(input, Shot, Read, Chroma, context.Exposure, context.Working, HashSeed.Of(NoiseSequence.SensorNoise, Seed, Hold.Period(Clock.At(context))))
                .Map(static pass => Some<EffectResult>(pass));
}

public sealed record FilmFlicker(
    [property: Description("Exposure swing of each flicker")] float Depth = 0f,
    [property: Description("Flicker changes per second")] float Rate = 60f,
    int Seed = 0) : IEffect<FilmFlicker>, IDomains<FilmFlicker> {
    public static Seq<DomainRule<FilmFlicker>> Domains { get; } = [
        DomainRule.Of(static (FilmFlicker state) => state.Depth, static _ => Scale.Free with { Usual = Some((0d, 0.5d)) }),
    ];

    public static FilmFlicker Default { get; } = new();

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Depth is 0f ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Depth is 0f ? Option<EffectResult>.None
            : Some<EffectResult>(new PixelPass.Generated(context.Extent, new ProceduralField.Flicker(
                input, Depth, (float)Clock.At(context).TotalSeconds * Rate, HashSeed.Of(NoiseSequence.FilmFlicker, Seed))));
}

public sealed record DamageMark(
    [property: Description("Chance marks show in each held period")] float Likelihood,
    Hold Hold,
    [property: Description("Share of marks drawn white, the rest dark")] float White) {
    public static DamageMark Default { get; } = new(0f, Hold.Create(NodaTime.Duration.FromSeconds(0.25d)), 0f);

    public FilmMark Marked(NodaTime.Duration time, int seed) => new(Likelihood, White, HashSeed.Of(NoiseSequence.FilmMarks, seed, Hold.Period(time)));
}

public sealed record FilmSpots(
    DamageMark Mark,
    Scatter Elements,
    [property: Description("0 draws sharp spots, 1 spots that fade from their center")][property: Range(0d, 1d)] float Softness = 0.3f) {
    public static FilmSpots Default { get; } =
        new(DamageMark.Default, new Scatter(ShortSideLength.Create(PixelExtent.Reference.Share(38.4d)), ShortSideLength.Create(PixelExtent.Reference.Share(0.96d))) { Density = 0.02f, Growth = 2f });

    public Fin<SpotMarks> Marked(PixelPass input, EffectContext context, NodaTime.Duration time, int seed)
        => context.Scattered(input, Elements with { Seed = Elements.Seed ^ seed }, NoiseSequence.FilmMarks, time, period: Mark.Hold.Period(time))
            .Map(elements => new SpotMarks(Mark.Marked(time, seed), elements, Softness));
}

public sealed record FilmScratches(
    DamageMark Mark,
    [property: Description("Scratches across the width of a picture")] float Count,
    ShortSideLength Width,
    [property: Description("Scratch changes per second")] float Rate) {
    public static FilmScratches Default { get; } = new(DamageMark.Default with { White = 0.7f }, 3f, ShortSideLength.Create(PixelExtent.Reference.Share(1.536d)), 1.2f);
}

public sealed record FilmHairs(
    DamageMark Mark,
    [property: Description("Hairs over a picture")] float Count,
    ShortSideLength Width,
    ShortSideLength Length,
    [property: Description("Bend of a hair in hair lengths")] float Curl,
    [property: Description("Hair changes per second")] float Rate) {
    public static FilmHairs Default { get; } =
        new(DamageMark.Default, 1f, ShortSideLength.Create(PixelExtent.Reference.Share(2.304d)), ShortSideLength.Create(PixelExtent.Reference.Share(153.6d)), 1f, 2.4f);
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
        FilmSpots.Default with { Mark = DamageMark.Default with { White = 0.5f } }, FilmSpots.Default with { Elements = FilmSpots.Default.Elements with { Seed = 1 } },
        FilmSpots.Default with { Elements = FilmSpots.Default.Elements with { Seed = 2 } }, FilmScratches.Default, FilmHairs.Default, new FilmWeave());

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Marked => Seq(Specks.Mark, Dirt.Mark, Blotches.Mark, Scratches.Mark, Hairs.Mark).Exists(static mark => mark.Likelihood > 0f);

    public EffectNeeds Needs => Marked || Weave.Moves ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        NodaTime.Duration time = Clock.At(context);
        return from marked in Marked ? Damaged(input, context, time).Map(static damaged => Some(damaged)) : Option<PixelPass>.None
               from shake in Weave.Moves
                   ? PoseShake.Validated(Weave.Rate, new Vector2(Weave.Across.Share, Weave.Down.Share), 0f, 1f, NoiseBasis.Perlin.Default.Noise.Octaves, HashSeed.Of(NoiseSequence.FilmWeave, Seed))
                       .Map(static shake => Some(shake))
                   : Option<PoseShake>.None
               select (shake.Map(held => marked.IfNone(input).Through(new CoordinateMap.Shaken(
                   held, (float)time.TotalSeconds, Matrix3x2.Identity, Matrix3x2.Identity, Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp)))) || marked).Map(static EffectResult (pass) => pass);
    }

    private Fin<PixelPass> Damaged(PixelPass input, EffectContext context, NodaTime.Duration time)
        => (Specks.Marked(input, context, time, Seed), Dirt.Marked(input, context, time, Seed), Blotches.Marked(input, context, time, Seed))
            .Apply(PixelPass (specks, dirt, blotches) => new PixelPass.Generated(context.Extent, new ProceduralField.FilmDamage(
                input, specks, dirt, blotches, Scratches.Mark.Marked(time, Seed), Scratches.Count, (float)Scratches.Width.Pixels(context.Extent), (float)time.TotalSeconds * Scratches.Rate,
                Hairs.Mark.Marked(time, Seed), Hairs.Count, (float)Hairs.Width.Pixels(context.Extent), (float)Hairs.Length.Pixels(context.Extent), Hairs.Curl, (float)time.TotalSeconds * Hairs.Rate)))
            .As();
}
