using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Chain;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct MarkTerms(float Likelihood, float White, HashSeed Seed);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct SpotTerms(MarkTerms Mark, CellTerms Cells);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct DamageMarks(
    SpotTerms Specks, SpotTerms Dirt, SpotTerms Blotches, MarkTerms Scratches, float ScratchCount, float ScratchWidth, float ScratchDrift, MarkTerms Hairs, float HairShare, float HairWidth,
    float HairLength, float HairCurl, float HairDrift, Octaves Octaves, float Exponent, float Randomness);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct FlickerGain(float Depth, float Position, Octaves Octaves, HashSeed Seed);

internal sealed record DamageMark(float Likelihood, Hold Hold, float White) {
    public static DamageMark Default { get; } = new(0f, Hold.Create(Duration.FromSeconds(6d / 24d)), 0f);

    public MarkTerms Terms(Duration time, int seed) => new(Likelihood, White, new HashSeed(seed, Hold.Period(time), 6u));
}

internal sealed record FilmSpots(DamageMark Mark, PointCells Cells) {
    public static FilmSpots Default { get; } = new(DamageMark.Default, new(ShortSideLength.Create(0.02f * ReferenceFrame.GreaterSide), 0.02f, 2f * 0.2f, 1f, 0f, 0.3f));

    public SpotTerms Terms(Duration time, int seed) => new(Mark.Terms(time, seed), Cells.Terms);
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
            ? state.Marked(input, time, context.Extent)
            : None;
        return state.WeaveX.IsNone && state.WeaveY.IsNone ? marked : state.Weave((float)time.TotalSeconds).Map(weave => Some(marked.IfNone(input).Through(weave)));
    }

    private PixelPass Marked(PixelPass input, Duration time, PixelExtent extent) {
        (float clock, float length, VoronoiNoise sites) = ((float)time.TotalSeconds, (float)HairLength.Pixels(extent), NoiseBasis.Voronoi.Default.Noise);
        return new PixelPass.Kernel(
            new PixelKernel<DamageMarks>(new DamageMarks(
                Specks.Terms(time, Seed), Dirt.Terms(time, Seed), Blotches.Terms(time, Seed), Scratches.Terms(time, Seed), ScratchCount, (float)ScratchWidth.Pixels(extent), clock * ScratchRate,
                Hairs.Terms(time, Seed),
                HairCount * length * length / ((float)extent.Width * extent.Height), (float)HairWidth.Pixels(extent), length, HairCurl, clock * HairRate,
                NoiseBasis.Perlin.Default.Octaves, sites.Exponent, sites.Randomness)),
            [input], extent);
    }

    private Fin<CoordinateMap> Weave(float clock) =>
        Pose.Validated(Vector2.Zero, 0f, Vector2.One, Vector2.Zero, Vector2.Zero).Map(CoordinateMap (rest) => new CoordinateMap.Shaken(
            rest, Matrix3x2.Identity,
            new PoseShake(clock, 0f, WeaveRate, new Vector2(WeaveX.Share, WeaveY.Share), 0f, 1f, NoiseBasis.Perlin.Default.Octaves, new HashSeed(Seed, 0u, 22u)), 0f, Sampling.Linear,
            (WrapMode.Clamp, WrapMode.Clamp)));
}

internal sealed record FilmFlicker(float Depth, float Rate, int Seed, Timing Timing) : IPixelStage<FilmFlicker> {
    public static FilmFlicker Default { get; } = new(0f, 5f * 0.5f * 24f, 0, Timing.Default);

    public static Fin<Option<PixelPass>> Pass(FilmFlicker state, PixelPass input, PassContext context) =>
        state.Depth is 0f ? None
            : Some<PixelPass>(new PixelPass.Kernel(
                new PixelKernel<FlickerGain>(new FlickerGain(
                    state.Depth, (float)state.Timing.At(context).TotalSeconds * state.Rate, NoiseBasis.Perlin.Default.Octaves, new HashSeed(state.Seed, 0u, 7u))),
                [input], context.Extent));
}
