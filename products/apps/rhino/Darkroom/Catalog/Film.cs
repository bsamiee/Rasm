using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Metal;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record DamageMark(float Likelihood, Hold Hold, float White) {
    public static DamageMark Default { get; } = new(0f, Hold.Create(Duration.FromSeconds(6d / 24d)), 0f);

    public Mark_parameters Parameters(Duration time, int seed) => new() { likelihood = Likelihood, white = White, seed = NoiseStream.FilmMarks.Seed(seed, Hold.Period(time)).Parameters };
}

internal sealed record FilmSpots(DamageMark Mark, PointCells Cells) {
    public static FilmSpots Default { get; } = new(DamageMark.Default, new(ShortSideLength.Create(0.02f * ReferenceFrame.GreaterSide), 0.02f, 2f * 0.2f, 1f, 0f, 0.3f));

    public Spot_parameters Parameters(Duration time, int seed) => new() { mark = Mark.Parameters(time, seed), cells = Cells.Parameters };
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

    public static Fin<Option<PixelPass>> Pass(FilmDamage state, PixelPass input, PassContext context) {
        Duration time = state.Timing.At(context);
        Option<PixelPass> marked = Seq(state.Specks.Mark, state.Dirt.Mark, state.Blotches.Mark, state.Scratches, state.Hairs).Exists(static mark => mark.Likelihood > 0f)
            ? Some<PixelPass>(state.Marked(input, time, context.Extent))
            : None;
        return state.WeaveX.IsNone && state.WeaveY.IsNone ? marked : state.Weave((float)time.TotalSeconds).Map(weave => Some(marked.IfNone(input).Through(weave)));
    }

    private PixelPass.Kernel Marked(PixelPass input, Duration time, PixelExtent extent) {
        (float clock, float length, VoronoiNoise sites) = ((float)time.TotalSeconds, (float)HairLength.Pixels(extent), NoiseBasis.Voronoi.Default.Noise);
        return new PixelPass.Kernel(
            new PixelKernel<Damage_marks>(new Damage_marks {
                specks = Specks.Parameters(time, Seed),
                dirt = Dirt.Parameters(time, Seed),
                blotches = Blotches.Parameters(time, Seed),
                scratches = Scratches.Parameters(time, Seed),
                scratch_count = ScratchCount,
                scratch_width = (float)ScratchWidth.Pixels(extent),
                scratch_drift = clock * ScratchRate,
                hairs = Hairs.Parameters(time, Seed),
                hair_share = HairCount * length * length / ((float)extent.Width * extent.Height),
                hair_width = (float)HairWidth.Pixels(extent),
                hair_length = length,
                hair_curl = HairCurl,
                hair_drift = clock * HairRate,
                strand_octaves = NoiseBasis.Perlin.Default.Noise.Octaves.Parameters,
                site_octaves = NoiseBasis.Perlin.Plain.Noise.Octaves.Parameters,
                site_exponent = sites.Exponent,
                site_randomness = sites.Randomness,
            }) { Tables = [PointCells.Quadrature] },
            [input], extent);
    }

    private Fin<CoordinateMap> Weave(float clock) =>
        PoseShake.Validated(WeaveRate, new Vector2(WeaveX.Share, WeaveY.Share), 0f, 1f, NoiseBasis.Perlin.Default.Noise.Octaves, NoiseStream.FilmWeave.Seed(Seed)).Map(CoordinateMap (shake) =>
            new CoordinateMap.Shaken(shake, clock, Matrix3x2.Identity, Matrix3x2.Identity, Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp)));
}

internal sealed record FilmFlicker(float Depth, float Rate, int Seed, Timing Timing) : IPixelStage<FilmFlicker> {
    public static FilmFlicker Default { get; } = new(0f, 5f * 0.5f * 24f, 0, Timing.Default);

    public static Fin<Option<PixelPass>> Pass(FilmFlicker state, PixelPass input, PassContext context) =>
        state.Depth is 0f ? None
            : Some<PixelPass>(new PixelPass.Kernel(
                new PixelKernel<Flicker_gain>(new Flicker_gain {
                    depth = state.Depth,
                    position = (float)state.Timing.At(context).TotalSeconds * state.Rate,
                    octaves = NoiseBasis.Perlin.Default.Noise.Octaves.Parameters,
                    seed = NoiseStream.FilmFlicker.Seed(state.Seed).Parameters,
                }),
                [input], context.Extent));
}
