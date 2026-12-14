using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record DamageMark(float Likelihood, Hold Hold, float White) {
    public static DamageMark Default { get; } = new(0f, Hold.Create(NodaTime.Duration.FromSeconds(6d / 24d)), 0f);

    public FilmMark Marked(NodaTime.Duration time, int seed) => new(Likelihood, White, NoiseStream.FilmMarks.Seed(seed, Hold.Period(time)));
}

internal sealed record FilmSpots(DamageMark Mark, PointCells Cells) {
    public static FilmSpots Default { get; } = new(DamageMark.Default, new(ShortSideLength.Create(0.02f * ReferenceFrame.GreaterSide), 0.02f, 2f * 0.2f, 1f, 0f, 0.3f));

    public SpotMarks Marked(NodaTime.Duration time, int seed) => new(Mark.Marked(time, seed), Cells);
}

internal sealed record FilmDamage(
    FilmSpots Specks, FilmSpots Dirt, FilmSpots Blotches, DamageMark Scratches, float ScratchCount, ShortSideLength ScratchWidth, float ScratchRate, DamageMark Hairs,
    float HairCount, ShortSideLength HairWidth, ShortSideLength HairLength, float HairCurl, float HairRate, float WeaveRate, int Seed, Timing Timing) : IPixelStage<FilmDamage> {
    public static FilmDamage Default { get; } = new(
        FilmSpots.Default with { Mark = DamageMark.Default with { White = 0.5f } }, FilmSpots.Default, FilmSpots.Default,
        DamageMark.Default with { White = 0.7f }, 3f, ShortSideLength.Create(0.0008f * ReferenceFrame.GreaterSide), 0.05f * 24f,
        DamageMark.Default, 1f, ShortSideLength.Create(0.0012f * ReferenceFrame.GreaterSide), ShortSideLength.Create(0.08f * ReferenceFrame.GreaterSide), 1f,
        0.1f * 24f, 5f * 0.05f * 0.5f * 24f, 0, Timing.Default);

    public Option<ShortSideLength> WeaveX { get; init; }
    public Option<ShortSideLength> WeaveY { get; init; }

    public static Fin<Option<PixelPass>> Pass(FilmDamage state, PixelPass input, PassContext context)
        => state.Timing.At(context) switch {
            var time => (Clock: (float)time.TotalSeconds, Marked: Seq(state.Specks.Mark, state.Dirt.Mark, state.Blotches.Mark, state.Scratches, state.Hairs).Exists(static mark => mark.Likelihood > 0f)) switch {
                var (clock, marked) => (marked ? Some<PixelPass>(state.Marked(input, context.Extent, time, clock)) : None) switch {
                    var film when state.WeaveX.IsNone && state.WeaveY.IsNone => film,
                    var film => PoseShake.Validated(
                            state.WeaveRate, new Vector2(state.WeaveX.Share, state.WeaveY.Share), 0f, 1f, NoiseBasis.Perlin.Default.Noise.Octaves, NoiseStream.FilmWeave.Seed(state.Seed))
                        .Map(shake => Some(film.IfNone(input).Through(
                            new CoordinateMap.Shaken(shake, clock, Matrix3x2.Identity, Matrix3x2.Identity, Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp))))),
                },
            },
        };

    private PixelPass.Generated Marked(PixelPass input, PixelExtent extent, NodaTime.Duration time, float clock)
        => new(extent, new ProceduralField.FilmDamage(
            input, Specks.Marked(time, Seed), Dirt.Marked(time, Seed), Blotches.Marked(time, Seed), Scratches.Marked(time, Seed), ScratchCount, (float)ScratchWidth.Pixels(extent),
            clock * ScratchRate, Hairs.Marked(time, Seed), HairCount, (float)HairWidth.Pixels(extent), (float)HairLength.Pixels(extent), HairCurl, clock * HairRate));
}

internal sealed record FilmFlicker(float Depth, float Rate, int Seed, Timing Timing) : IPixelStage<FilmFlicker> {
    public static FilmFlicker Default { get; } = new(0f, 5f * 0.5f * 24f, 0, Timing.Default);

    public static Fin<Option<PixelPass>> Pass(FilmFlicker state, PixelPass input, PassContext context)
        => state.Depth is 0f ? None
            : Some<PixelPass>(new PixelPass.Generated(context.Extent, new ProceduralField.Flicker(
                input, state.Depth, (float)state.Timing.At(context).TotalSeconds * state.Rate, NoiseStream.FilmFlicker.Seed(state.Seed))));
}
