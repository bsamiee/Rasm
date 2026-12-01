using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Metal.Encoding;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record DamageMark(float Likelihood, Hold Hold, float White) {
    public static DamageMark Default { get; } = new(0f, Hold.Create(Duration.FromSeconds(6d / 24d)), 0f);

    public MarkParameters Parameters(Duration time, int seed) => new() { Likelihood = Likelihood, White = White, Seed = new HashSeed(seed, Hold.Period(time), 6u).Parameters };
}

internal sealed record FilmSpots(DamageMark Mark, PointCells Cells) {
    public static FilmSpots Default { get; } = new(DamageMark.Default, new(ShortSideLength.Create(0.02f * ReferenceFrame.GreaterSide), 0.02f, 2f * 0.2f, 1f, 0f, 0.3f));

    public SpotParameters Parameters(Duration time, int seed) => new() { Mark = Mark.Parameters(time, seed), Cells = Cells.Parameters };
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
        Fin<Option<PixelPass>> marked = Seq(state.Specks.Mark, state.Dirt.Mark, state.Blotches.Mark, state.Scratches, state.Hairs).Exists(static mark => mark.Likelihood > 0f)
            ? state.Marked(input, time, context.Extent).Map(static pass => Some(pass))
            : Option<PixelPass>.None;
        return state.WeaveX.IsNone && state.WeaveY.IsNone ? marked : marked.Bind(held => state.Weave((float)time.TotalSeconds).Map(weave => Some(held.IfNone(input).Through(weave))));
    }

    private Fin<PixelPass> Marked(PixelPass input, Duration time, PixelExtent extent) {
        (float clock, float length, VoronoiNoise sites) = ((float)time.TotalSeconds, (float)HairLength.Pixels(extent), NoiseBasis.Voronoi.Default.Noise);
        return PointCells.Quadrature.Map(PixelPass (rule) => new PixelPass.Kernel(
            new PixelKernel<DamageMarks>(new DamageMarks {
                Specks = Specks.Parameters(time, Seed),
                Dirt = Dirt.Parameters(time, Seed),
                Blotches = Blotches.Parameters(time, Seed),
                Scratches = Scratches.Parameters(time, Seed),
                ScratchCount = ScratchCount,
                ScratchWidth = (float)ScratchWidth.Pixels(extent),
                ScratchDrift = clock * ScratchRate,
                Hairs = Hairs.Parameters(time, Seed),
                HairShare = HairCount * length * length / ((float)extent.Width * extent.Height),
                HairWidth = (float)HairWidth.Pixels(extent),
                HairLength = length,
                HairCurl = HairCurl,
                HairDrift = clock * HairRate,
                StrandOctaves = NoiseBasis.Perlin.Default.Noise.Octaves.Parameters,
                SiteOctaves = NoiseBasis.Perlin.Plain.Noise.Octaves.Parameters,
                SiteExponent = sites.Exponent,
                SiteRandomness = sites.Randomness,
            }),
            [input, rule], extent));
    }

    private Fin<CoordinateMap> Weave(float clock) =>
        PoseShake.Validated(WeaveRate, new Vector2(WeaveX.Share, WeaveY.Share), 0f, 1f, NoiseBasis.Perlin.Default.Noise.Octaves, new HashSeed(Seed, 0u, 22u)).Map(CoordinateMap (shake) =>
            new CoordinateMap.Shaken(shake, clock, Matrix3x2.Identity, Matrix3x2.Identity, Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp)));
}

internal sealed record FilmFlicker(float Depth, float Rate, int Seed, Timing Timing) : IPixelStage<FilmFlicker> {
    public static FilmFlicker Default { get; } = new(0f, 5f * 0.5f * 24f, 0, Timing.Default);

    public static Fin<Option<PixelPass>> Pass(FilmFlicker state, PixelPass input, PassContext context) =>
        state.Depth is 0f ? None
            : Some<PixelPass>(new PixelPass.Kernel(
                new PixelKernel<FlickerGain>(new FlickerGain {
                    Depth = state.Depth,
                    Position = (float)state.Timing.At(context).TotalSeconds * state.Rate,
                    Octaves = NoiseBasis.Perlin.Default.Noise.Octaves.Parameters,
                    Seed = new HashSeed(state.Seed, 0u, 7u).Parameters,
                }),
                [input], context.Extent));
}
