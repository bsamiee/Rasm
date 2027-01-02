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
using Rasm.Imaging.Shading;
using Rasm.Imaging.Warping;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class MatrixCoefficients {
    public static readonly MatrixCoefficients Rec601 = new("rec601", YbrConfiguration.Rec601);
    public static readonly MatrixCoefficients Rec709 = new("rec709", YbrConfiguration.Rec709);
    public static readonly MatrixCoefficients Rec2020 = new("rec2020", YbrConfiguration.Rec2020);

    public YbrConfiguration Ybr { get; }

    public Vector3 Luminance => new((float)Ybr.Kr, (float)Ybr.Kg, (float)Ybr.Kb);

    public Fin<Picture> Decomposed(Picture input, EffectContext context, Func<Picture, Fin<Picture>> planes)
        => context.Transmitted(input, light => {
            Configuration signal = new(ybrConfig: Ybr);
            ColorTransform forward = ColorTransform.Of([context.Codes.Encode, new ColorTransform.Affine(Gamut.Columns(signal, ColourSpace.Rgb, signal, ColourSpace.Ypbpr))]);
            return from back in forward.Inverse()
                   from processed in planes(new Picture.Transformed(light.Straight, forward))
                   select light.Recolored(new Picture.Transformed(processed.Opaque, back));
        });
}

public sealed record Glitch(
    Scatter Blocks,
    Factor Aspect,
    [property: Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] ShortSideLength TearPeriod,
    Angle SplitDirection,
    [property: Range(0f, 1f)] float SplitJitter,
    [property: Range(0f, 1f)] float Slide,
    MatrixCoefficients Matrix,
    [property: Usual(-1d, 1d)] float LumaCorruption,
    [property: Usual(-1d, 1d)] float ChromaCorruption,
    WrapMode Wrap,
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
        Factor.Unit, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f, MatrixCoefficients.Rec709, 0f, 0f, WrapMode.Clamp, 0) {
        BlockShift = ShortSideLength.Create(0.02f),
    };

    public Option<ShortSideLength> BlockShift { get; init; }
    public Option<ShortSideLength> BlockLift { get; init; }
    public Option<ShortSideLength> Tear { get; init; }
    public ShortSideLength Split { get; init; } = ShortSideLength.Create(0f);

    [Usual(0d, 2d)] public float RedSplit { get; init; } = 1f;

    [Usual(0d, 2d)] public float BlueSplit { get; init; } = 1f;

    [Range(0d, 16d)] public float CorruptionStops { get; init; } = 4f;

    public Vector2 Freeze { get; init; }
    public Angle Heading { get; init; }
    public Option<ShortSideLength> Snap { get; init; }
    public Option<ShortSideLength> Drift { get; init; }

    [Range(0f, 1f)]
    public float Torn { get; init; }

    public ShortSideLength Ragged { get; init; } = ShortSideLength.Create(0.05f);

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public ShortSideLength Strip { get; init; } = ShortSideLength.Create(0.02f);

    [Range(0f, 1f)]
    public float Evenness { get; init; }

    public Option<ShortSideLength> Joint { get; init; }

    [Range(0f, 1f)] public Option<float> Divided { get; init; }

    [Range(0f, 64f)]
    public float Wraps { get; init; }

    [Range(0f, 1f)]
    public float Fall { get; init; }

    [Range(0f, 1f)]
    public float Grain { get; init; }

    public Option<Clip> Clip { get; init; }
    public NodaTime.Duration Carried { get; init; } = NodaTime.Duration.FromMilliseconds(250);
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

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (NodaTime.Duration time, _, uint period) = Clock.At(context);
        return from blocks in context.Scattered(input, Blocks with { Seed = Seed ^ Blocks.Seed }, time, draw: period)
               from motion in Clip.Traverse(clip => context.Clip(clip).Map(held => clip.Motion(context, held))).As()
               let encoding = context.Codes
               let linear = encoding.Transfer is Transfer.Linear
               let codes = linear ? input : new Picture.Transformed(context.Decoded(input), encoding.Encode)
               let signal = new DamagedSignal(this, codes, blocks) { Motion = motion.Flatten().Map(static held => (held.Vectors, held.Field, held.Pace)) }
               let damaged = context.Generated(signal)
               select Some<EffectResult>(new EffectResult.Replacement(linear ? damaged : context.Encoded(new Picture.Transformed(damaged, encoding.Decode))) {
                   Moves = Moves ? Some(new Warp(new WarpMap.Offsets(context.Generated(signal with { Moves = true }),
                       new Matrix4x4(Matrix3x2.CreateScale(1f / context.Extent.ShortSide)) with { M33 = 0f, M34 = 1f }) { Sampling = Sampling.Nearest }) { Sampler = new(Sampling.Nearest, Wrap, Wrap) }) : None,
               });
    }
}

public sealed record DamagedSignal(Glitch Settings, Picture Codes, PointScatter Blocks) : PictureGenerator {
    public Option<(Picture Vectors, shading_motion_field Field, float Pace)> Motion { get; init; }
    public bool Moves { get; init; }
}
