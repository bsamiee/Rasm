using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Chain;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct MarkTerms(float Likelihood, float White, uint Period);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct SpotTerms(MarkTerms Mark, CellTerms Cells);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct DamageMarks(
    SpotTerms Specks, SpotTerms Dirt, SpotTerms Blotches, MarkTerms Scratches, float ScratchCount, float ScratchWidth, float ScratchDrift, MarkTerms Hairs, float HairShare, float HairWidth,
    float HairLength, float HairCurl, float HairDrift, float Detail, float Roughness, float Lacunarity, float Exponent, float Randomness, int Seed, uint Stream);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct FlickerGain(float Depth, float Position, float Detail, float Roughness, float Lacunarity, int Seed, uint Period, uint Stream);

internal sealed record DamageMark(float Likelihood, Hold Hold, float White) {
    public static DamageMark Default { get; } = new(0f, Hold.Create(Duration.FromSeconds(6d / 24d)), 0f);

    public MarkTerms Terms(Duration time) => new(Likelihood, White, Hold.Period(time));
}

internal sealed record FilmSpots(DamageMark Mark, PointCells Cells) {
    public static FilmSpots Default { get; } = new(DamageMark.Default, new(ShortSideLength.Create(0.02f * ReferenceFrame.GreaterSide), 0.02f, 2f * 0.2f, 1f, 0f, 0.3f));

    public SpotTerms Terms(Duration time) => new(Mark.Terms(time), Cells.Terms);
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
        (float clock, float length, Octaves octaves, VoronoiNoise sites) =
            ((float)time.TotalSeconds, (float)HairLength.Pixels(extent), NoiseBasis.Perlin.Default.Octaves, NoiseBasis.Voronoi.Default.Noise);
        return new PixelPass.Kernel(
            new PixelKernel<DamageMarks>(new DamageMarks(
                Specks.Terms(time), Dirt.Terms(time), Blotches.Terms(time), Scratches.Terms(time), ScratchCount, (float)ScratchWidth.Pixels(extent), clock * ScratchRate, Hairs.Terms(time),
                HairCount * length * length / ((float)extent.Width * extent.Height), (float)HairWidth.Pixels(extent), length, HairCurl, clock * HairRate, octaves.Detail, octaves.Roughness,
                octaves.Lacunarity, sites.Exponent, sites.Randomness, Seed, 6u)),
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
                    state.Depth, (float)state.Timing.At(context).TotalSeconds * state.Rate, NoiseBasis.Perlin.Default.Octaves.Detail, NoiseBasis.Perlin.Default.Octaves.Roughness,
                    NoiseBasis.Perlin.Default.Octaves.Lacunarity, state.Seed, 0u, 7u)),
                [input], context.Extent));
}
