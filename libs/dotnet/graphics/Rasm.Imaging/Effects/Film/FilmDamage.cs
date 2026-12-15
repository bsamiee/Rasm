using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Effects.Film;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DamageMark(
    [property: Description("Chance marks show in each held period")] float Likelihood,
    Hold Hold,
    [property: Description("Share of marks drawn white, the rest dark")] float White) {
    public static DamageMark Default { get; } = new(0f, Hold.Create(NodaTime.Duration.FromSeconds(0.25d)), 0f);

    public FilmMark Marked(NodaTime.Duration time, int seed) => new(Likelihood, White, HashSeed.Of(NoiseStream.FilmMarks, seed, Hold.Period(time)));
}

public sealed record FilmSpots(DamageMark Mark, PointCells Cells) {
    public static FilmSpots Default { get; } = new(DamageMark.Default, new PointCells(ShortSideLength.Of(38.4d, PixelExtent.Reference), 0.02f, 0.4f, 1f, 0f, 0.3f));

    public SpotMarks Marked(NodaTime.Duration time, int seed) => new(Mark.Marked(time, seed), Cells);
}

public sealed record FilmScratches(
    DamageMark Mark,
    [property: Description("Scratches across the width of a picture")] float Count,
    ShortSideLength Width,
    [property: Description("Scratch changes per second")] float Rate) {
    public static FilmScratches Default { get; } = new(DamageMark.Default with { White = 0.7f }, 3f, ShortSideLength.Of(1.536d, PixelExtent.Reference), 1.2f);
}

public sealed record FilmHairs(
    DamageMark Mark,
    [property: Description("Hairs over a picture")] float Count,
    ShortSideLength Width,
    ShortSideLength Length,
    [property: Description("Bend of a hair in hair lengths")] float Curl,
    [property: Description("Hair changes per second")] float Rate) {
    public static FilmHairs Default { get; } =
        new(DamageMark.Default, 1f, ShortSideLength.Of(2.304d, PixelExtent.Reference), ShortSideLength.Of(153.6d, PixelExtent.Reference), 1f, 2.4f);
}

public sealed record FilmWeave([property: Description("Weave changes per second")] float Rate = 3f) {
    [Description("Sideways sway of the gate, and none holds it")] public Option<ShortSideLength> Across { get; init; }
    [Description("Vertical sway of the gate, and none holds it")] public Option<ShortSideLength> Down { get; init; }

    public bool Moves => Across.IsSome || Down.IsSome;
}

public sealed record FilmDamage(FilmSpots Specks, FilmSpots Dirt, FilmSpots Blotches, FilmScratches Scratches, FilmHairs Hairs, FilmWeave Weave, int Seed = 0)
    : IEffect<FilmDamage> {
    public static FilmDamage Default { get; } = new(
        FilmSpots.Default with { Mark = DamageMark.Default with { White = 0.5f } }, FilmSpots.Default, FilmSpots.Default, FilmScratches.Default, FilmHairs.Default, new FilmWeave());

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Marked => Seq(Specks.Mark, Dirt.Mark, Blotches.Mark, Scratches.Mark, Hairs.Mark).Exists(static mark => mark.Likelihood > 0f);

    public EffectNeeds Needs => Marked || Weave.Moves ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) {
        NodaTime.Duration time = Clock.At(context);
        float seconds = (float)time.TotalSeconds;
        Option<PixelPass> marked = Marked
            ? Some<PixelPass>(new PixelPass.Generated(context.Extent, new ProceduralField.FilmDamage(
                input, Specks.Marked(time, Seed), Dirt.Marked(time, Seed), Blotches.Marked(time, Seed),
                Scratches.Mark.Marked(time, Seed), Scratches.Count, (float)Scratches.Width.Pixels(context.Extent), seconds * Scratches.Rate,
                Hairs.Mark.Marked(time, Seed), Hairs.Count, (float)Hairs.Width.Pixels(context.Extent), (float)Hairs.Length.Pixels(context.Extent), Hairs.Curl, seconds * Hairs.Rate)))
            : None;
        return Weave.Moves
            ? PoseShake.Validated(Weave.Rate, new Vector2(Weave.Across.Share, Weave.Down.Share), 0f, 1f, NoiseBasis.Perlin.Default.Noise.Octaves, HashSeed.Of(NoiseStream.FilmWeave, Seed))
                .Map(shake => Some(marked.IfNone(input).Through(
                    new CoordinateMap.Shaken(shake, seconds, Matrix3x2.Identity, Matrix3x2.Identity, Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp)))))
            : marked;
    }
}
