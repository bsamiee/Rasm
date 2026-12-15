using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Effects.Video;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Glitch(
    ShortSideLength BlockWidth,
    ShortSideLength BlockHeight,
    [property: Description("Share of blocks each held frame moves and corrupts")] float BlockDensity,
    [property: Description("Height of one sawtooth of tearing")] ShortSideLength TearPeriod,
    Angle SplitDirection,
    [property: Description("Share by which split reach varies from one held frame to the next")] float SplitJitter,
    [property: Description("Share of split reach the red and blue channels smear across")] float Slide,
    [property: Description("Luma matrix separating the planes that corruption bends")] VideoStandard Matrix,
    [property: Description("Bend of luma inside a corrupted block")] float LumaCorruption,
    [property: Description("Bend of chroma inside a corrupted block")] float ChromaCorruption,
    [property: Description("Edge rule where moved blocks and split channels read past the picture")] WrapMode Wrap,
    int Seed) : IEffect<Glitch> {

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

    [Description("Farthest a moved block travels across")]
    public Option<ShortSideLength> BlockShift { get; init; }

    [Description("Farthest a moved block travels up or down")]
    public Option<ShortSideLength> BlockLift { get; init; }

    [Description("Sideways sweep of each sawtooth of tearing")]
    public Option<ShortSideLength> Tear { get; init; }

    [Description("Reach of the red and blue channels away from green")]
    public Option<ShortSideLength> Split { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;

    private bool Moves => (BlockDensity is not 0f && (BlockShift.IsSome || BlockLift.IsSome)) || Tear.IsSome;

    private bool Corrupts => BlockDensity is not 0f && (LumaCorruption is not 0f || ChromaCorruption is not 0f);

    public EffectNeeds Needs => Moves || Split.IsSome || Corrupts ? Clock.Needs : EffectNeeds.None;

    // --- [PIPELINE]

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Corrupts
            ? Matrix.Decomposed(Displaced(input, context).IfNone(input), context, signal => Corrupted(signal, context)).Map(static corrupted => Some(corrupted))
            : Displaced(input, context);

    private Option<PixelPass> Displaced(PixelPass input, EffectContext context)
        => Split.Map(PixelPass (split) => new PixelPass.Warped(input, Separated(
                Offsets(context), Vector2.TransformNormal(new Vector2(-(float)split.Pixels(context.Extent), 0f), Matrix3x2.CreateRotation(-(float)SplitDirection.Radians)), context)))
            || Moved(Offsets(context)).Map(input.Through);

    private Seq<WarpSample> Separated(PixelPass.Generated plane, Vector2 reach, EffectContext context)
        => (CoordinateMap.Integrated(context.Integration, tau => Sample(plane, reach * (float)(1d - Slide + Slide * tau), Vector4.UnitX))
            + CoordinateMap.Integrated(context.Integration, tau => Sample(plane, reach * (float)(Slide * (1d - tau) - 1d), Vector4.UnitZ)))
            .Add(Sample(plane, Vector2.Zero, new Vector4(0f, 1f, 0f, 1f)));

    private WarpSample Sample(PixelPass.Generated plane, Vector2 reach, Vector4 gains)
        => new(
            Moved(plane).Fold(
                new CoordinateMap.Offsets(plane, Matrix4x4.Create(Vector4.Zero, Vector4.Zero, new Vector4(reach, 0f, 0f), Vector4.UnitW), Sampling.Linear, (Wrap, Wrap)),
                static (CoordinateMap split, CoordinateMap moved) => new CoordinateMap.Composed(moved, split)),
            gains);

    private Option<CoordinateMap> Moved(PixelPass.Generated plane)
        => Moves ? Some<CoordinateMap>(new CoordinateMap.Offsets(plane, Matrix4x4.CreateScale(1f, 1f, 0f), Sampling.Nearest, (Wrap, Wrap))) : None;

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
