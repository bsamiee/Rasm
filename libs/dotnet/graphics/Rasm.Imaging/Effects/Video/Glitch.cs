using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Effects.Video;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Glitch(
    ShortSideLength BlockWidth, ShortSideLength BlockHeight, float BlockDensity, ShortSideLength TearPeriod, Angle SplitDirection, float SplitJitter, float Slide,
    VideoStandard Matrix, float LumaCorruption, float ChromaCorruption, WrapMode Wrap, int Seed) : IEffect<Glitch> {

    // --- [STATE]

    public static Glitch Default { get; } = new(
        ShortSideLength.Create(2f), ShortSideLength.Create(0.2f), 0f, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f, VideoStandard.Rec601, 0f, 0f, WrapMode.Periodic, 0);

    public static Glitch Corruption { get; } = Default with {
        BlockWidth = ShortSideLength.Of(57.6d, PixelExtent.Reference),
        BlockHeight = ShortSideLength.Of(57.6d, PixelExtent.Reference),
        BlockDensity = 0.2f,
        BlockShift = ShortSideLength.Of(7.68d, PixelExtent.Reference),
        ChromaCorruption = 0.6f,
        Hold = Hold.Create(NodaTime.Duration.FromSeconds(0.5d)),
    };

    public static Glitch BlockGlitch { get; } = Default with {
        BlockDensity = 0.2f,
        BlockShift = ShortSideLength.Of(96d, PixelExtent.Reference),
        Split = ShortSideLength.Of(57.6d, PixelExtent.Reference),
        Hold = Hold.Create(NodaTime.Duration.FromSeconds(1d / 12d)),
    };

    public Option<ShortSideLength> BlockShift { get; init; }
    public Option<ShortSideLength> BlockLift { get; init; }
    public Option<ShortSideLength> Tear { get; init; }
    public Option<ShortSideLength> Split { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;

    private bool Moves => (BlockDensity is not 0f && (BlockShift.IsSome || BlockLift.IsSome)) || Tear.IsSome;

    private bool Corrupts => BlockDensity is not 0f && (LumaCorruption is not 0f || ChromaCorruption is not 0f);

    public EffectNeeds Needs => Moves || Split.IsSome || Corrupts ? Clock.Needs : EffectNeeds.None;

    // --- [PIPELINE]

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (Displaced(input, context), Corrupts) switch {
            (var displaced, true) => Matrix.Decomposed(displaced.IfNone(input), context, signal => Corrupted(signal, context)).Map(static corrupted => Some(corrupted)),
            (var displaced, false) => displaced,
        };

    private Option<PixelPass> Displaced(PixelPass input, EffectContext context)
        => (Split.IsSome, Moves) switch {
            (true, _) => Some<PixelPass>(new PixelPass.Warped(input, Separated(Sampled(Offsets(context)), context))),
            (false, true) => Some<PixelPass>(new PixelPass.Warped(input, [new WarpSample(Moved(Offsets(context)), Vector4.One)])),
            (false, false) => None,
        };

    private Seq<WarpSample> Separated(Func<double, Vector4, WarpSample> sample, EffectContext context)
        => (CoordinateMap.Integrated(context.Integration, tau => sample(1d - Slide + Slide * tau, Vector4.UnitX))
            + CoordinateMap.Integrated(context.Integration, tau => sample(Slide * (1d - tau) - 1d, Vector4.UnitZ)))
        .Add(sample(0d, new Vector4(0f, 1f, 0f, 1f)));

    private Func<double, Vector4, WarpSample> Sampled(PixelPass.Generated plane)
        => (share, gains) => new CoordinateMap.Offsets(
                plane,
                Matrix4x4.Create(
                    Vector4.Zero, Vector4.Zero,
                    new Vector4(Vector2.TransformNormal(new Vector2((float)(-share * Split.Pixels(plane.Extent)), 0f), Matrix3x2.CreateRotation(-(float)SplitDirection.Radians)), 0f, 0f),
                    Vector4.UnitW),
                Sampling.Linear,
                (Wrap, Wrap)) switch {
                    var split when Moves => new WarpSample(new CoordinateMap.Composed(Moved(plane), split), gains),
                    var split => new WarpSample(split, gains),
                };

    private CoordinateMap.Offsets Moved(PixelPass.Generated plane) => new(plane, Matrix4x4.CreateScale(1f, 1f, 0f), Sampling.Nearest, (Wrap, Wrap));

    // --- [FIELDS]

    private PixelPass.Generated Offsets(EffectContext context)
        => new(context.Extent, new ProceduralField.GlitchOffsets(
            Block(context.Extent), new Vector2((float)BlockShift.Pixels(context.Extent), (float)BlockLift.Pixels(context.Extent)), SplitJitter, BlockDensity,
            (float)Tear.Pixels(context.Extent), (float)TearPeriod.Pixels(context.Extent), Field(context)));

    private PixelPass.Generated Corrupted(PixelPass signal, EffectContext context)
        => new(context.Extent, new ProceduralField.GlitchCorruption(signal, Block(context.Extent), BlockDensity, LumaCorruption, ChromaCorruption, Field(context)));

    private Vector2 Block(PixelExtent extent) => new((float)BlockWidth.Pixels(extent), (float)BlockHeight.Pixels(extent));

    private HashSeed Field(EffectContext context) => HashSeed.Of(NoiseStream.Glitch, Seed, Hold.Period(Clock.At(context)));
}
