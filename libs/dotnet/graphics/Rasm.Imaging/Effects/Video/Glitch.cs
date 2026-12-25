using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Effects.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Glitch(
    [property: Description("Spacing, size, and probability of damaged blocks")] Scatter Blocks,
    [property: Description("Block width divided by height")] Factor Aspect,
    [property: Description("Height of one sawtooth of tearing")] ShortSideLength TearPeriod,
    Angle SplitDirection,
    [property: Description("Share by which split reach varies from one held frame to the next")][property: Range(0f, 1f)] float SplitJitter,
    [property: Description("Share of split reach the red and blue channels smear across")][property: Range(0f, 1f)] float Slide,
    [property: Description("Luma matrix separating the planes that corruption bends")] VideoStandard Matrix,
    [property: Description("Bend of luma inside a corrupted block")] float LumaCorruption,
    [property: Description("Bend of chroma inside a corrupted block")] float ChromaCorruption,
    [property: Description("Edge rule where moved blocks and split channels read past the picture")] WrapMode Wrap,
    int Seed) : IEffect<Glitch>, IDomains<Glitch> {
    public static Seq<DomainRule<Glitch>> Domains { get; } = [
        DomainRule.Of(static (Glitch state) => state.Blocks.Density.Value, static _ => Scale.Percent with { Usual = Some((0d, 0.6d)) }),
    ];

    public static Glitch Default { get; } = new(
        new Scatter(ShortSideLength.Create(0.035f), ShortSideLength.Create(0.0175f)) {
            Density = new Varying<float>(0.18f) {
                Follows = Some<Coverage>(CoverageSource.Scattered.Default with {
                    Elements = CoverageSource.Scattered.Default.Elements with { Life = NodaTime.Duration.FromSeconds(3d) },
                }),
                Least = 0.2f,
            },
            Evenness = 0.75f, Sizes = Distribution.PerLevel(1f, 3), Levels = 3,
        },
        Factor.Unit, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f, VideoStandard.Rec601, 0f, 0f, WrapMode.Periodic, 0) {
        BlockShift = ShortSideLength.Create(0.02f),
    };

    [Description("Farthest a moved block travels across")]
    public Option<ShortSideLength> BlockShift { get; init; }

    [Description("Farthest a moved block travels up or down")]
    public Option<ShortSideLength> BlockLift { get; init; }

    [Description("Sideways sweep of each sawtooth of tearing")]
    public Option<ShortSideLength> Tear { get; init; }

    [Description("Reach of the red and blue channels away from green")]
    public ShortSideLength Split { get; init; } = ShortSideLength.Create(0f);

    [Description("Red separation relative to the split reach")]
    public float RedSplit { get; init; } = 1.3f;

    [Description("Blue separation relative to the split reach")]
    public float BlueSplit { get; init; } = 0.7f;

    [Description("Range of signal corruption in stops")]
    public float CorruptionStops { get; init; } = 4f;

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(1d / 12d)) };

    public static EffectLook<Glitch> Corruption
        => new("Corruption", Default with {
            BlockShift = ShortSideLength.Create(0.008f),
            ChromaCorruption = 0.6f,
        }) { Motions = [new Motion(Property.Of(static (Glitch state) => state.Blocks.Density.Value).Key, MotionCurve.Bursts.Default)] };

    public static EffectLook<Glitch> BlockGlitch
        => new("Block Glitch", Default with {
            Aspect = Factor.Clamped(6f),
            BlockShift = ShortSideLength.Create(0.1f),
            Split = ShortSideLength.Create(0.06f),
        }) { Motions = Corruption.Motions.Add(new Motion(Property.Of(static (Glitch state) => state.Split).Key, MotionCurve.Bursts.Default)) };

    private bool Moves => (!Blocks.IsEmpty && (BlockShift.IsSome || BlockLift.IsSome)) || Tear.IsSome;
    private bool Corrupts => !Blocks.IsEmpty && CorruptionStops is not 0f && (LumaCorruption is not 0f || ChromaCorruption is not 0f);

    public EffectNeeds Needs => (Moves, Corrupts, Split > 0f) switch {
        (false, false, false) => EffectNeeds.None,
        (false, false, true) when SplitJitter is 0f => Blocks.Needs,
        _ => Blocks.Timed(Clock) + Clock.Needs,
    };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => !Moves && !Corrupts && Split <= 0f ? Option<EffectResult>.None
            : from sized in Fault.Unless(
                  (Tear.IsNone || TearPeriod > 0f) && CorruptionStops is >= 0f and <= 16f && SplitJitter is >= 0f and <= 1f && Slide is >= 0f and <= 1f
                  && float.IsFinite(LumaCorruption) && float.IsFinite(ChromaCorruption) && float.IsFinite(RedSplit) && float.IsFinite(BlueSplit),
                  ImagingReason.Range, (TearPeriod, CorruptionStops, RedSplit, BlueSplit))
              let sample = Clock.At(context)
              from blocks in context.Scattered<Glitch>(input, Blocks with { Seed = Seed ^ Blocks.Seed }, sample.Time, period: sample.Period)
              from result in Moves || Split > 0f
                  ? Some<EffectResult>(new EffectResult.Movement(Displaced(context, blocks)) {
                      Finish = Corrupts ? Some<Func<PixelPass, Fin<PixelPass>>>(warped => Corrupted(warped, context, blocks)) : None,
                  })
                  : Corrupted(input, context, blocks).Map(static pass => Some<EffectResult>(pass))
              select result;

    private Fin<PixelPass> Corrupted(PixelPass input, EffectContext context, PointScatter blocks)
        => Matrix.Decomposed(input, context,
            signal => context.Field(new ProceduralField.GlitchCorruption(signal, blocks, (float)Aspect, LumaCorruption, ChromaCorruption, CorruptionStops)));

    private Seq<WarpSample> Displaced(EffectContext context, PointScatter blocks) {
        PixelExtent extent = context.Extent;
        PixelPass plane = context.Field(new ProceduralField.GlitchOffsets(
            blocks, (float)Aspect, new Vector2((float)BlockShift.Pixels(extent), (float)BlockLift.Pixels(extent)),
            SplitJitter, (float)Tear.Pixels(extent), (float)TearPeriod.Pixels(extent)));
        CoordinateMap moved = new CoordinateMap.Offsets(plane, Matrix4x4.CreateScale(1f, 1f, 0f), Sampling.Nearest, (Wrap, Wrap));
        Vector2 reach = Vector2.TransformNormal(new Vector2(-(float)Split.Pixels(extent), 0f), Matrix3x2.CreateRotation(-(float)SplitDirection.Radians));
        return Split <= 0f ? [new WarpSample(moved, Vector4.One)]
            : (Samples(RedSplit * reach, Vector4.UnitX) + Samples(-BlueSplit * reach, Vector4.UnitZ)).Add(Sample(Vector2.Zero, new Vector4(0f, 1f, 0f, 1f)));

        Seq<WarpSample> Samples(Vector2 shift, Vector4 gains)
            => Slide is 0f || shift == Vector2.Zero ? [Sample(shift, gains)]
                : CoordinateMap.Integrated(context.Integration, tau => Sample(shift * (float)(1d - Slide + Slide * tau), gains));

        WarpSample Sample(Vector2 shift, Vector4 gains) {
            CoordinateMap split = SplitJitter is 0f || shift == Vector2.Zero
                ? new CoordinateMap.Planar(Matrix3x2.CreateTranslation(shift), Sampling.Linear, (Wrap, Wrap))
                : new CoordinateMap.Offsets(plane, Matrix4x4.Create(Vector4.Zero, Vector4.Zero, new Vector4(shift, 0f, 0f), Vector4.UnitW), Sampling.Linear, (Wrap, Wrap));
            return new WarpSample(Moves ? new CoordinateMap.Composed(moved, split) : split, gains);
        }
    }
}
