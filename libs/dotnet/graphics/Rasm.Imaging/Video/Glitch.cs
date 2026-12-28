using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class MatrixCoefficients {
    public static readonly MatrixCoefficients Rec601 = new("rec601", YbrConfiguration.Rec601);
    public static readonly MatrixCoefficients Rec709 = new("rec709", YbrConfiguration.Rec709);

    public YbrConfiguration Ybr { get; }

    public Vector3 Luminance => new((float)Ybr.Kr, (float)Ybr.Kg, (float)Ybr.Kb);

    [Description("A picture whose planes of luma and color differences were worked on apart")]
    public Fin<Picture> Decomposed(Picture input, EffectContext context, Func<Picture, Fin<Picture>> planes)
        => context.Transmitted(input, light => {
            Configuration signal = new(ybrConfig: Ybr);
            ColorTransform forward = ColorTransform.Of([context.Codes.Encode, new ColorTransform.Affine(Gamut.Columns(signal, ColourSpace.Rgb, signal, ColourSpace.Ypbpr))]);
            return from back in forward.Inverse()
                   from processed in planes(new Picture.Point(light.Straight, forward))
                   select light.Recolored(new Picture.Point(processed.Opaque, back));
        });
}

public sealed record Glitch(
    [property: Description("Spacing, size, and probability of damaged blocks")] Scatter Blocks,
    [property: Description("Block width divided by height")] Factor Aspect,
    [property: Description("Height of one sawtooth of tearing")][property: Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] ShortSideLength TearPeriod,
    Angle SplitDirection,
    [property: Description("Share by which split reach varies from one held frame to the next")][property: Range(0f, 1f)] float SplitJitter,
    [property: Description("Share of split reach the red and blue channels smear across")][property: Range(0f, 1f)] float Slide,
    [property: Description("Luma matrix separating the planes that corruption bends")] MatrixCoefficients Matrix,
    [property: Description("Bend of luma inside a corrupted block")][property: Usual(-1d, 1d)] float LumaCorruption,
    [property: Description("Bend of chroma inside a corrupted block")][property: Usual(-1d, 1d)] float ChromaCorruption,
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
            Evenness = 0.75f, Sizes = Patterns.Distribution.PerLevel(1f, 3), Levels = 3,
        },
        Factor.Unit, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f, MatrixCoefficients.Rec709, 0f, 0f, WrapMode.Clamp, 0) {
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
    [Usual(0d, 2d)] public float RedSplit { get; init; } = 1f;

    [Description("Blue separation relative to the split reach")]
    [Usual(0d, 2d)] public float BlueSplit { get; init; } = 1f;

    [Description("Range of signal corruption in stops")]
    [Range(0d, 16d)] public float CorruptionStops { get; init; } = 4f;

    [Description("Share of its picture a block replaces across and down by the line through its center")]
    public Vector2 Freeze { get; init; }

    [Description("Direction lines run along and slide in")]
    public Angle Heading { get; init; }

    [Description("Grid blocks and lines move on")]
    public Option<ShortSideLength> Snap { get; init; }

    [Description("Farthest lines drift smoothly from band to band")]
    public Option<ShortSideLength> Drift { get; init; }

    [Description("Share of bands that come apart into strips")]
    [Range(0f, 1f)]
    public float Torn { get; init; }

    [Description("Farthest a strip of a torn band slides")]
    public ShortSideLength Ragged { get; init; } = ShortSideLength.Create(0.05f);

    [Description("Mean height of those strips")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public ShortSideLength Strip { get; init; } = ShortSideLength.Create(0.02f);

    [Description("Share of chance taken out of the heights of bands and strips, all of it for slices of one width")]
    [Range(0f, 1f)]
    public float Evenness { get; init; }

    [Description("Height over which a strip passes into the next by a slanted step")]
    public Option<ShortSideLength> Joint { get; init; }

    [Description("Share of blocks that divide in four again, on one grid where none lies over another. Without it blocks fall freely")]
    [Range(0f, 1f)] public Option<float> Divided { get; init; }

    [Description("Times the luma of a block runs through its range, which turns form into contour stripes")]
    [Range(0f, 64f)]
    public float Wraps { get; init; }

    [Description("Share of each run spent coming back down, one half to mirror")]
    [Range(0f, 1f)]
    public float Fall { get; init; }

    [Description("Share of a run by which grain thins a stripe into dots on its slope")]
    [Range(0f, 1f)]
    public float Grain { get; init; }

    [Description("Clip whose motion carries blocks and strips along")]
    public Option<Clip> Clip { get; init; }

    [Description("Time of the clip's motion by which a block is carried and a strip slides. Below 0 they run against it")]
    public NodaTime.Duration Carried { get; init; } = NodaTime.Duration.FromMilliseconds(250);

    [Description("How far the clip moves in a second where every block breaks, down to none at a tenth of it. Omit to break blocks wherever they fall")]
    public Option<ShortSideLength> Waking { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(1d / 12d)) };

    public static EffectLook<Glitch> Corruption
        => new("Corruption", Default with {
            BlockShift = ShortSideLength.Create(0.008f),
            ChromaCorruption = 0.6f,
            Wrap = WrapMode.Periodic,
        }) { Motions = [new Motion(Property.Of(static (Glitch state) => state.Blocks.Density.Value).Key, MotionCurve.Bursts.Default)] };

    public static EffectLook<Glitch> BlockGlitch
        => new("Block Glitch", Default with {
            Aspect = Factor.Clamped(6f),
            BlockShift = ShortSideLength.Create(0.1f),
            Split = ShortSideLength.Create(0.06f),
            RedSplit = 1.3f,
            BlueSplit = 0.7f,
            Wrap = WrapMode.Periodic,
        }) { Motions = Corruption.Motions.Add(new Motion(Property.Of(static (Glitch state) => state.Split).Key, MotionCurve.Bursts.Default)) };

    private bool Moves => (!Blocks.IsEmpty && (BlockShift.IsSome || BlockLift.IsSome || Freeze != Vector2.Zero || Clip.IsSome)) || Tear.IsSome || Drift.IsSome || Torn > 0f;
    private bool Corrupts => !Blocks.IsEmpty && (Wraps > 0f || (CorruptionStops is not 0f && (LumaCorruption is not 0f || ChromaCorruption is not 0f)));

    public bool Idle => !Moves && !Corrupts && Split <= 0f;

    public EffectNeeds Needs => (!Moves && !Corrupts && SplitJitter is 0f ? Blocks.Needs : Blocks.Timed(Clock) + Clock.Needs) + Clip.Map(static clip => EffectNeeds.FromSettings(clip)).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from blocks in context.Scattered(input, Blocks with { Seed = Seed ^ Blocks.Seed }, Clock.At(context).Time, draw: Clock.At(context).Period)
           from motion in Clip.Traverse(clip => context.Clip(clip).Map(held => clip.Motion(context, held))).As()
           let transfer = context.Codes
           let codes = transfer is Transfer.Linear ? input : new Picture.Point(context.Decoded(input), transfer.Encode)
           let signal = new ProceduralField.DamagedSignal(
               codes, blocks, (float)Aspect, TearPeriod, Strip, Wrap, Matrix.Luminance) {
               Motion = motion.Flatten().Map(held => (held.Vectors, held.Field, (float)Carried.TotalSeconds * held.Pace)), Speeds = new Vector2(0.1f, 1f) * Waking.Share,
               Divided = Divided, Shift = new Vector2(BlockShift.Share, BlockLift.Share), Freeze = Freeze,
               Heading = Vector2.TransformNormal(Vector2.UnitX, Matrix3x2.CreateRotation((float)Heading.Radians)),
               Split = Vector2.TransformNormal(new Vector2(-(float)Split, 0f), Matrix3x2.CreateRotation(-(float)SplitDirection.Radians)),
               Lean = new Vector3(RedSplit, 0f, -BlueSplit), Snap = Snap.Share, Tear = Tear.Share, Drift = Drift.Share, Torn = Torn, Ragged = (float)Ragged, Evenness = Evenness, Joint = Joint.Share,
               Jitter = SplitJitter, Smear = Slide, Luma = LumaCorruption, Chroma = ChromaCorruption, Stops = CorruptionStops, Wraps = Wraps, Fall = Fall, Grain = Grain,
           }
           let damaged = context.Field(signal)
           select Some<EffectResult>(new EffectResult.Replacement(transfer is Transfer.Linear ? damaged : context.Encoded(new Picture.Point(damaged, transfer.Decode))) {
               Moves = Some(new Warp(new WarpMap.Offsets(context.Field(signal with { Moves = true }),
                   new Matrix4x4(Matrix3x2.CreateScale(1f / context.Extent.ShortSide)) with { M33 = 0f, M34 = 1f })) { Sampler = new(Sampling.Nearest, Wrap, Wrap) }).Filter(_ => Moves),
           });
}
