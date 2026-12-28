using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Video;
using UnitsNet;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Deband(
    [property: Unit(RatioUnit.DecimalFraction)][property: Range(0f, 1f)][property: Usual(0d, 0.04d)] float Threshold = 2f / byte.MaxValue,
    [property: Unit(RatioUnit.DecimalFraction)][property: Range(0f, 4f)] float Dither = 1f) : IEffect<Deband> {
    public static Deband Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));

    bool IEffect<Deband>.Idle => (float)Radius is 0f && Dither is 0f;

    public Option<EffectReach> Reach(EffectContext context) => context.Reach(Evened(new Picture.Frame(), context));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Some(context.Replacement(Evened(input, context)));

    private Debanding Evened(Picture input, EffectContext context)
        => new(input, (float)double.Min(Radius.Pixels(context.Canvas), int.Max(context.Canvas.Width, context.Canvas.Height)), Threshold, Dither) {
            Origin = context.Origin,
            Stored = context.Depth.Bind(static depth => depth.Levels).Map(static levels => 1f / levels.MaxCode).IfNone(1f / byte.MaxValue),
            Curve = context.Signal is Transfer.Linear ? context.Display.Encoding.Transfer : new Transfer.Linear(), Working = context.Working,
        };
}

public sealed record Debanding(Picture Picture, float Radius, float Threshold, float Dither) : PictureGenerator {
    public float Stored { get; init; } = 1f / byte.MaxValue;

    public Transfer Curve { get; init; } = new Transfer.Linear();
    public Gamut Working { get; init; } = Gamut.StandardRgb;

    public Point Origin { get; init; }
}

public sealed record Defringe([property: Unit(RatioUnit.DecimalFraction)][property: Range(0f, 1f)] float Amount = 1f) : IEffect<Defringe> {
    public static Defringe Default { get; } = new();
    public static Seq<EffectLook<Defringe>> Looks { get; } = [new("Purple", Default), new("Green", new Defringe { Hue = Angle.FromDegrees(120d) }), new("Every Hue", new Defringe { HueWidth = Angle.FromDegrees(180d) })];

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(6d));
    [Range(0.1f, 16f)] public float Contrast { get; init; } = 2f;
    public Angle Hue { get; init; } = Angle.FromDegrees(288d);
    [Range(0d, double.Pi, MinimumIsExclusive = true)]
    public Angle HueWidth { get; init; } = Angle.FromDegrees(60d);

    public Option<EffectReach> Reach(EffectContext context) => context.Reach(Cleaned(context));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Amount is 0f || (float)Radius is 0f ? Option<EffectResult>.None : Some<EffectResult>(new Picture.Filtered(input, Cleaned(context)));

    private FringeRemoval Cleaned(EffectContext context)
        => new((float)Radius.Pixels(context.Canvas), Contrast, Amount, (float)Hue.Revolutions, (float)HueWidth.Revolutions, context.Working);
}

public sealed record FringeRemoval(float Radius, float Contrast, float Amount, float Hue, float HueWidth, Gamut Working) : ImageFilter;

public sealed record Deflicker : IEffect<Deflicker> {
    public static Deflicker Default { get; } = new();

    public Fraction Amount { get; init; } = Fraction.MaxValue;
    [Range(0d, double.PositiveInfinity)] public float Limit { get; init; } = 1f;
    [Range(0d, double.PositiveInfinity)] public NodaTime.Duration Rise { get; init; } = NodaTime.Duration.FromMilliseconds(200);
    [Range(0d, double.PositiveInfinity)] public NodaTime.Duration Fall { get; init; } = NodaTime.Duration.FromMilliseconds(200);

    public bool Idle => Amount == Fraction.MinValue || Limit is 0f;
    public EffectNeeds Needs => new() { Time = true, Shot = true };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Playback.Match(
            Some: shot => Restored(input, context, shot), None: static () => Option<EffectResult>.None);

    private Fin<Option<EffectResult>> Restored(Picture input, EffectContext context, Shot shot) {
        Measurement.Luminance reading = new(FrameStatistic.LogMean) { Working = context.Working };
        Picture levels = reading.Of(input);
        SteadyReading steady = new(NodaTime.Duration.FromSeconds(1d / shot.Rate), Rise, Fall);
        return from target in context.Live ? (reading with { Steady = steady }).Of(input)
                   : context.Beside.Map(frames => frames.Index().Aggregate(levels.Opaque, (held, frame) => BlendingMode.Normal.Composite(
                       held, (reading with { Working = frame.Item.Context.Working }).Of(frame.Item.Light).Opaque, 1f / (frame.Index + 2), [])))
               select Some<EffectResult>(new Picture.Filtered(input, new FlickerRemoval(levels, target, (float)Amount, Limit)));
    }
}

public sealed record FlickerRemoval(Picture Levels, Picture Steady, float Amount, float Limit) : ImageFilter;

public closed record Dehaze : IEffect<Dehaze> {
    public sealed record Measured : Dehaze {
        [Range(0f, 8f)] public float Selectivity { get; init; } = 1f;
        [Range(0.01f, 1f)] public float Spread { get; init; } = 0.07f;
    }

    public sealed record Depth : Dehaze {
        [Range(0f, float.MaxValue)] public float Density { get; init; } = 0.015f;
        public Unicolour Air { get; init; } = new(ColourSpace.RgbLinear, 1d);
        public ShortSideLength RefinementRadius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));
        [Range(float.Epsilon, 1f)] public float EdgeTolerance { get; init; } = 0.04f;
    }

    public static Dehaze Default { get; } = new Measured();
    public static Seq<EffectLook<Dehaze>> Looks { get; } = [new(nameof(Measured), Default), new(nameof(Depth), new Depth()), new("Mist", new Measured { Strength = -0.5f })];

    [Range(-1f, 1f)] public float Strength { get; init; } = 0.65f;
    [Range(float.Epsilon, 1f)] public float MinimumTransmission { get; init; } = 0.1f;
    [Range(0f, 1f)] public float AirTolerance { get; init; } = 0.25f;

    public EffectNeeds Needs => this is Depth { Density: not 0f } && Strength is not 0f ? new EffectNeeds { Guides = [PlaneRole.Depth] } : EffectNeeds.None;

    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads
           let frame = (Picture)new Picture.Frame()
           from refined in Refining(frame, context).Match(Some: filter => reads(filter).ToOption(), None: static () => Some(new EffectReach(0)))
           from cleared in reads(Clearing(this is Depth ? Some(frame) : None, context)).ToOption()
           select refined + cleared;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this is { Strength: 0f } or Depth { Density: 0f } ? Option<EffectResult>.None
            : from veil in this is Depth depth ? context.Required(PlaneRole.Depth).Map(distances => Some(context.Generated(new DepthVeil(distances, depth.Density)))) : Option<Picture>.None
              let refined = veil.Map(plane => Refining(input, context).Fold(plane, static (held, filter) => new Picture.Filtered(held, filter)))
              from clearing in Clearing(refined, context).In(input, context)
              select Some<EffectResult>(new Picture.Filtered(input, clearing));

    private Option<ImageFilter.Guided> Refining(Picture input, EffectContext context)
        => this is Depth { EdgeTolerance: var tolerance, RefinementRadius: var width }
            && (int)double.Round(double.Min(int.Max(context.Canvas.Width, context.Canvas.Height), width.Pixels(context.Canvas)), MidpointRounding.ToEven) is > 0 and var radius
            ? Some(new ImageFilter.Guided(input, radius, tolerance, context.Working) { Scalar = true }) : None;

    private LocalToneFilter Clearing(Option<Picture> veil, EffectContext context)
        => new([], context.Working) {
            Haze = (this switch {
                Measured measured => new HazeRemoval(Strength) { Selectivity = measured.Selectivity, Spread = measured.Spread },
                Depth depth => new HazeRemoval(Strength, Some(context.Working.Linear(depth.Air).AsVector3())) { Veil = veil },
            }) with { MinimumTransmission = MinimumTransmission, AirTolerance = AirTolerance },
        };
}

public sealed record DepthVeil(Picture Distances, float Density) : PictureGenerator;

public sealed record NoiseRemoval(
    [property: Range(0f, 8f)] float Luminance = 1f,
    [property: Range(0f, 8f)] float Chroma = 2f) : IEffect<NoiseRemoval>, IDomains<NoiseRemoval> {
    public static NoiseRemoval Default { get; } = new();

    public static Seq<DomainRule<NoiseRemoval>> Domains { get; } = [
        .. Seq<Expression<Func<NoiseRemoval, float>>>(static state => state.Luminance, static state => state.Chroma)
            .Map(static strength => DomainRule.Of(strength, static _ => Scale.Free.Within(0d, 8d) with { Usual = Some((0d, 3d)) })),
    ];

    [Range(1, 12)] public int Levels { get; init; } = 5;

    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public Option<float> Clipping { get; init; }

    public Option<NoiseProfile> Profile { get; init; }

    public Coverage Strength { get; init; } = Coverage.Whole;

    private Option<NoiseProfile> Known => Profile.Filter(static held => !held.Sizes.IsEmpty);

    private float Clipped => Clipping.IfNone(float.PositiveInfinity);

    private NoiseReduction Quieting => new(Luminance, Chroma, Levels) { Profile = Profile, Clipping = Clipped };

    public bool Idle => this is { Luminance: 0f, Chroma: 0f };

    public EffectNeeds Needs => Strength.Needs;

    public Option<EffectReach> Reach(EffectContext context)
        => from placed in Strength.Reach(context)
           from quiet in context.Reach(Quieting with { Profile = Known || Some(NoiseProfile.Even(Levels)) })
           select placed | quiet;

    public Option<Func<PixelReader, IRenderer, IO<NoiseRemoval>>> Measuring()
        => Known.IsSome ? None : Some<Func<PixelReader, IRenderer, IO<NoiseRemoval>>>((picture, renderer) =>
            NoiseProfile.Found(picture, renderer, Levels, Clipped).Map(found => this with { Profile = found || Profile }));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Strength.Plane(input, context).Map(placed => Some<EffectResult>(new Picture.Filtered(input, Quieting with { Strength = placed })));
}

public sealed record NoiseReduction(float Luminance, float Chroma, int Levels) : ImageFilter {
    public Option<NoiseProfile> Profile { get; init; }
    public float SmoothShare { get; init; } = 0.25f;
    public float Clipping { get; init; } = float.PositiveInfinity;
    public Option<Picture> Strength { get; init; }
}

public sealed record NoiseProfile(
    [property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Shot,
    [property: Range(0f, float.MaxValue)] float Read) {
    public Seq<NoisePower> Sizes { get; init; }

    internal const int Usual = 5;

    internal static IO<Option<NoiseProfile>> Found(PixelReader picture, IRenderer renderer, int sizes = Usual, float clipping = float.PositiveInfinity)
        => picture.Sampled(side: 1 << 10, most: 4).Bind(squares => renderer.Measured(Picture.Of(squares).Read(new Measurement.Noise(sizes) { ClippingLevel = clipping }).ToOption()));

    internal static NoiseProfile Even(int sizes) => new(1f, 0f) { Sizes = toSeq(Enumerable.Repeat(new NoisePower(1f, 1f), sizes)).Strict() };
}

public sealed record NoisePower([property: Range(0f, float.MaxValue)] float Light, [property: Range(0f, float.MaxValue)] float Color);

public closed record Healing : IEffect<Healing> {
    public sealed record Matched : Healing {
        public ShortSideLength SearchDistance { get; init; } = ShortSideLength.Create(0.1f);
        public Angle Course { get; init; } = Angle.Zero;
        public Option<ShortSideLength> Aside { get; init; }
        [Range(1, 4)] public int Radius { get; init; } = 3;
        [Range(0f, 16f)][Usual(0.2d, 1d)] public float Spread { get; init; } = 0.5f;
        [Range(1, 8)] public int Rounds { get; init; } = 3;
        public Coverage Source { get; init; } = Coverage.Whole;
        public int Seed { get; init; }
    }

    public sealed record Cloned(Vector2 Offset) : Healing;

    public sealed record Recorded : Healing;

    public sealed record Smoothed : Healing;

    private static readonly Coverage s_spot = new CoverageSource.Shape(ShapePrimitive.Default with { Width = ShortSideLength.Create(0.04f), Height = ShortSideLength.Create(0.04f) }, ShortSideLength.Create(0.004f));

    public static Healing Default { get; } = new Matched { Holes = Coverage.Dust, SearchDistance = ShortSideLength.Create(0.02f) };

    public static Seq<EffectLook<Healing>> Looks { get; } = [
        new("Dust", Default), new("Negative", Default with { Holes = new CoverageSource.Dust { Dark = 0f } }), new("Film", new Recorded { Holes = new CoverageSource.Dust { Frames = true } }),
        new(nameof(Matched), new Matched()), new(nameof(Cloned), new Cloned(new Vector2(0.1f, 0f))), new(nameof(Recorded), new Recorded()), new(nameof(Smoothed), new Smoothed()),
    ];

    public Coverage Holes { get; init; } = s_spot;

    public Option<ShortSideLength> Widest { get; init; }

    public RepairStage Stage { get; init; } = RepairStage.Density;

    [Range(0f, float.MaxValue)][Usual(0d, 1d)] public float Grain { get; init; } = 1f;

    public Option<NoiseProfile> Noise { get; init; }

    private Option<NoiseProfile> Known => Noise.Filter(static held => !held.Sizes.IsEmpty);

    public Option<Func<PixelReader, IRenderer, IO<Healing>>> Measuring()
        => Grain is 0f || Known.IsSome ? None : Some<Func<PixelReader, IRenderer, IO<Healing>>>((picture, renderer) =>
            NoiseProfile.Found(picture, renderer).Map(found => this with { Noise = found || Noise }));

    public EffectNeeds Needs => EffectNeeds.FromSettings(this) + (this is Recorded ? new EffectNeeds { Shot = true, Time = true } : EffectNeeds.None);

    public Healing Over(Healing held) => Holes == s_spot ? this with { Holes = held.Holes, Widest = held.Widest } : this;

    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads.Filter(_ => this is not Recorded)
           from holes in Holes.Reach(context)
           from source in Patches.Reach(context)
           from repair in Filled(new Picture.Frame(), new Picture.Frame(), Patches.Layers.IsEmpty ? None : Some<Picture>(new Picture.Frame()), context).ToOption()
           from filled in reads(repair with { Noise = Known || Some(NoiseProfile.Even(NoiseProfile.Usual)) }).ToOption()
           select (holes | source) + filled;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from place in Holes.Plane(input, context)
           from allowed in Patches.Plane(input, context)
           from filled in place.Traverse(plane => Filled(input, plane, allowed, context)).As()
           select filled.Map(EffectResult (repair) => new Picture.Filtered(input, repair));

    private Coverage Patches => this is Matched { Source: var source } ? source : Coverage.Whole;

    private RepairFilter Around(Picture place, EffectContext context)
        => new(new Picture.Positional(place, new PositionalOperation.Channels(place, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.InputRed))) {
            Stage = Stage, Widest = (Widest.Map(across => across.Pixels(context.Canvas)) || Holes.Across(context)).Map(static across => (float)across), Origin = context.Origin, Grain = Grain, Noise = Known,
        };

    private Fin<(Picture Open, Picture Closed)> Lent(Picture light, EffectContext context)
        => Holes.Plane(light, context).Map(place => (
            Open: place.Fold(light, static (whole, plane) => new Picture.Positional(whole, new PositionalOperation.Channels(
                new Picture.Masked(whole, [
                    new Mask(MaskOperation.Multiply, MaskKey.Rising(PixelMeasure.Red, 0f, 1f / byte.MaxValue), Some(plane), Inverted: true),
                    new Mask(MaskOperation.Multiply, MaskKey.Alpha, None, Inverted: false),
                ]),
                ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceRed))),
            Closed: place.Fold(light, (whole, plane) => new Picture.Filtered(whole, Around(plane, context)))));

    private Fin<RepairFilter> Filled(Picture input, Picture place, Option<Picture> allowed, EffectContext context) {
        RepairFilter around = Around(place, context);
        return this switch {
            Matched matched => around with {
                Patches = new PatchSearch(Pixels(matched.SearchDistance)) {
                    Course = matched.Course, Aside = matched.Aside.Map(Pixels), Radius = matched.Radius, Spread = matched.Spread, Rounds = matched.Rounds, Within = allowed,
                    Seed = unchecked((uint)matched.Seed),
                },
            },
            Cloned cloned => around with { Donors = [new RepairDonor(input, Recorded: false) { Offset = Vector2.Round(cloned.Offset * context.Canvas.ShortSide) }] },
            Recorded => context.Beside.Bind(static beside => beside.Traverse(static held => ((Healing)held.State).Lent(held.Light, held.Context)).As()).Map(frames => around with {
                Donors = frames.Map(frame => new RepairDonor(frame.Open, Recorded: true) {
                    Motion = Some((context.Motion(new Picture.Filtered(input, around), frame.Closed), ShadingTypes.shading_motion_field_displacement(1f), 1f)),
                }).Strict(),
            }),
            Smoothed => around,
        };

        float Pixels(ShortSideLength length) => (float)length.Pixels(context.Canvas);
    }
}

public sealed record DefectSearch(float Threshold, Gamut Working) : ImageFilter {
    public Option<((Picture Picture, Option<Picture> Motion) Before, (Picture Picture, Option<Picture> Motion) After)> Frames { get; init; }
    public float Spots { get; init; } = 4f;
    public float Softness { get; init; } = 0.25f;
    public float Isolation { get; init; } = 6f;
    public float Reach { get; init; } = 20f;
    public float Dark { get; init; } = 1f;
    public float Bright { get; init; } = 1f;
    public float Growth { get; init; } = 2f;
    public Option<Picture> Kept { get; init; }
}

public sealed record RepairFilter(Picture Holes) : ImageFilter {
    public Seq<RepairDonor> Donors { get; init; }
    public Option<PatchSearch> Patches { get; init; }
    public RepairStage Stage { get; init; } = RepairStage.Density;
    public float Black { get; init; } = 0.002f;
    public Sampling Sampling { get; init; } = Sampling.Nearest;
    public Option<float> Widest { get; init; }
    public Point Origin { get; init; }
    public float Grain { get; init; }
    public Option<NoiseProfile> Noise { get; init; }
    public RepairResult Result { get; init; } = RepairResult.Picture;

    internal bool Measures => Result != RepairResult.Picture;
}

public sealed record RepairDonor(Picture Picture, bool Recorded) {
    public Vector2 Offset { get; init; }
    public Option<(Picture Vectors, shading_motion_field Field, float Seconds)> Motion { get; init; }
}

public sealed record PatchSearch(float Reach) {
    public Angle Course { get; init; } = Angle.Zero;
    public Option<float> Aside { get; init; }
    public int Radius { get; init; } = 3;
    public float Faith { get; init; } = 0.2f;
    public float Spread { get; init; } = 0.5f;
    public int Rounds { get; init; } = 3;
    public Option<Picture> Within { get; init; }
    public Option<Picture> Places { get; init; }
    public uint Seed { get; init; }
}

[SmartEnum<string>]
public sealed partial class RepairStage {
    public static readonly RepairStage Light = new("light");
    public static readonly RepairStage Photons = new("photons");
    public static readonly RepairStage Density = new("density");
}

[SmartEnum]
public sealed partial class RepairResult {
    public static readonly RepairResult Picture = new();
    public static readonly RepairResult Evidence = new();
    public static readonly RepairResult Places = new();
}

public closed record Deblurring : IEffect<Deblurring> {
    public sealed record Focus : Deblurring {
        public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(4d));
        public LensPupil Pupil { get; init; } = LensPupil.Round;
    }

    public sealed record Shake : Deblurring {
        public ShortSideLength Length { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(12d));
        public Angle Direction { get; init; } = Angle.Zero;
        [Range(-0.5d, 0.5d)][Usual(-0.02d, 0.02d)] public Angle Turn { get; init; } = Angle.Zero;
    }

    public sealed record Corners : Deblurring {
        [Range(0d, double.PositiveInfinity)] public ShortSideLength Deviation { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(2d));
    }

    public sealed record Pictured(Option<string> Path = default) : Deblurring, IDomains<Pictured> {
        [Range(1, 64)][Usual(1d, 9d)] public int Columns { get; init; } = 1;
        [Range(1, 64)][Usual(1d, 9d)] public int Rows { get; init; } = 1;

        public static Seq<DomainRule<Pictured>> Domains { get; } = [DomainRule.Of(static (Pictured state) => state.Path, static _ => EffectFiles.Picture)];
    }

    public static Deblurring Default { get; } = new Focus();
    public static Seq<EffectLook<Deblurring>> Looks { get; } = [new(nameof(Focus), Default), new(nameof(Shake), new Shake()), new(nameof(Corners), new Corners())];

    [Range(0.000001f, 1f)][Usual(0.001d, 0.01d)] public float Noise { get; init; } = 0.003f;

    [Range(0f, 1000f)][Usual(0d, 60d)] public float Smoothness { get; init; } = 10f;

    [Range(0f, 1000f)][Usual(0.1d, 1d)] public float Overshoot { get; init; } = 0.5f;

    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public Option<float> Clipping { get; init; }

    [Range(1, 16)][Usual(3d, 5d)] public int Rounds { get; init; } = 4;

    public Coverage Strength { get; init; } = Coverage.Whole;

    public bool Idle
        => this switch {
            Focus focus => (float)focus.Radius is 0f,
            Shake shake => (float)shake.Length is 0f && shake.Turn == Angle.Zero,
            Corners corners => (float)corners.Deviation is 0f,
            Pictured pictured => pictured.Path.IsNone,
        };

    public EffectNeeds Needs => Strength.Needs + (this is Pictured { Path: var path } ? new EffectNeeds { Images = path.ToSeq() } : EffectNeeds.None);

    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads
           from placed in Strength.Reach(context)
           from restoring in Restoring(context).ToOption()
           from reach in reads(restoring.Filter).ToOption()
           select placed | reach * restoring.Times;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from placed in Strength.Plane(input, context)
           from restoring in Restoring(context)
           from sharp in context.Smaller(input, restoring.Times, smaller => new Picture.Filtered(smaller(input), restoring.Filter with { Strength = placed }))
           select Some<EffectResult>(sharp);

    private Fin<(int Times, DeblurFilter Filter)> Restoring(EffectContext context) {
        double across = this switch {
            Focus focus => 2d * focus.Radius.Pixels(context.Canvas) * focus.Pupil.Reach,
            Shake shake => shake.Length.Pixels(context.Canvas) + double.Abs((double)shake.Turn.Radians) * context.Canvas.Point(Vector2.One).Length() / 2d,
            Corners corners => corners.Deviation.Pixels(context.Canvas) * (DeblurFilter.MostTaps - 1) / DeblurFilter.MostDeviation,
            Pictured => 0d,
        };
        int times = int.Max(1, (int)double.Ceiling(across / (DeblurFilter.MostTaps - 1)));
        return (this switch {
            Focus focus => new PointSpread.Bokeh(focus.Pupil, new Vector4((float)focus.Radius.Pixels(context.Canvas) / times)).Drawn(context.Canvas).Map(static Blur (spread) => spread),
            Shake shake => Fin.Succ<Blur>(new ShakenBlur((float)(shake.Length.Pixels(context.Canvas) / times) * new Vector2(float.Cos((float)shake.Direction.Radians), float.Sin((float)shake.Direction.Radians)), (float)shake.Turn.Radians)),
            Corners corners => Fin.Succ<Blur>(new CornerBlur((float)corners.Deviation.Pixels(context.Canvas) / times)),
            Pictured pictured => pictured.Path.ToFin(Fault.Of(ImagingReason.Missing, nameof(Pictured.Path))).Bind(context.Image).Map(frame => Picture.Of(frame, context.Encoding))
                .Map(Blur (spreads) => pictured is { Columns: 1, Rows: 1 } ? spreads : new BlurSheet(spreads, pictured.Columns, pictured.Rows)),
        }).Bind(blur => PixelExtent.Validated((context.Canvas.Width + times - 1) / times, (context.Canvas.Height + times - 1) / times).Map(whole => (times, new DeblurFilter(blur) {
            Window = context.Window.Map(held => (whole, new Point(held.Origin.X / times, held.Origin.Y / times))),
            Noise = Noise, Smoothness = Smoothness, Overshoot = Overshoot, Clipping = Clipping.IfNone(float.PositiveInfinity), Rounds = Rounds,
        })));
    }
}

public sealed record DeblurFilter(Blur Blur) : ImageFilter {
    public const int MostTaps = 255;
    public const int MostDeviation = 21;
    public float Noise { get; init; } = 0.003f;
    public float Smoothness { get; init; } = 10f;
    public float Overshoot { get; init; } = 0.5f;
    public float Clipping { get; init; } = float.PositiveInfinity;
    public int Rounds { get; init; } = 4;
    public WrapMode Border { get; init; } = WrapMode.Clamp;
    public Option<Picture> Strength { get; init; }
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
}

public sealed record ShakenBlur(Vector2 Way, float Turn = 0f);

public sealed record CornerBlur(float Deviation);

public sealed record BlurSheet(Picture Spreads, int Columns, int Rows);

public readonly union Blur(Picture, ShakenBlur, CornerBlur, BlurSheet);

public sealed record Cutout : IEffect<Cutout>, IDomains<Cutout> {
    public static Cutout Default { get; } = new();
    public static Cutout Clip { get; } = new() { Edge = Foreground.Clip };
    public static Cutout Sky { get; } = new() { Matte = Coverage.Sky, Edge = Foreground.Sky };
    public static Seq<DomainRule<Cutout>> Domains { get; } = [DomainRule.Of(static (Cutout state) => state.Backdrop, static _ => EffectFiles.Picture)];

    public Coverage Matte { get; init; } = new CoverageSource.Subject();

    public Foreground Edge { get; init; } = Foreground.Hair;

    public Option<string> Backdrop { get; init; }

    public Option<Unicolour> Color { get; init; }

    public Option<DepthRelight> Light { get; init; }

    private bool Steady => Edge.HalfLife > NodaTime.Duration.Zero;

    public EffectNeeds Needs => Matte.Needs + Light.Map(static light => light.Needs).IfNone(EffectNeeds.None) + new EffectNeeds { Images = Backdrop.ToSeq(), Time = Steady, Shot = Steady };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from image in Backdrop.Traverse(context.Image).As()
           from color in Color.Traverse(held => context.Table([held])).As()
           let grounds = color.Map(Picture (texel) => new Picture.Filtered(new Picture.Positional(texel, new PositionalOperation.AlphaConversion(AlphaConvention.Associated)), new ImageFilter.Scale(context.Extent, Resampling.Nearest))).ToSeq()
               + image.Map(frame => new PictureSequence(frame.Extent, 1d, _ => Picture.Of(frame, context.Encoding)).Covering(0, context.Extent)).ToSeq()
           let scene = grounds.Head.Map(ground => grounds.Tail.Fold(ground, static (below, layer) => BlendingMode.Normal.Composite(below, layer, 1f, [])))
           from shown in context.Playback.Filter(_ => Steady).Match<Fin<Option<Picture>>>(
               Some: shot => Streamed(input, shot.Rate, context).Bind(found => found.Traverse(frame => Shown(input, frame.Settings, parts => context.Generated(frame with { Settings = parts }), scene, context)).As()),
               None: () => Still(input, scene, context))
           select shown.Map(static picture => (EffectResult)picture);

    private Fin<Option<Picture>> Still(Picture input, Option<Picture> scene, EffectContext context)
        => Parted(input, context).Bind(found => found.Traverse(settings => Shown(input, settings, parts => new Picture.Filtered(input, parts), scene, context)).As());

    private Fin<Option<ForegroundFilter>> Parted(Picture input, EffectContext context) => Matte.Plane(input, context).Map(plane => plane.Map(matte => new ForegroundFilter(matte, Edge)));

    private Fin<Picture> Shown(Picture input, ForegroundFilter settings, Func<ForegroundFilter, Picture> drawn, Option<Picture> scene, EffectContext context)
        => from lit in Light.Traverse(light => light.Over(drawn(settings with { Part = ForegroundPart.Subject }), context).Map(subject => drawn(settings).Recolored(subject.Opaque))).As()
           select scene.Match(
               Some: behind => lit.Match(
                   Some: cutout => new Picture.Filtered(input, settings with {
                       Part = ForegroundPart.Composed,
                       Scene = Some(behind),
                       Lit = Some((cutout, drawn(settings with { Part = ForegroundPart.Backdrop }))),
                   }),
                   None: () => drawn(settings with { Part = ForegroundPart.Composed, Scene = Some(behind) })),
               None: () => lit.IfNone(() => drawn(settings)));

    private Fin<Option<PartedFrame>> Streamed(Picture input, double rate, EffectContext context)
        => StreamFrame.Keys(context, [], context.Number + 1, number => NodaTime.Duration.FromSeconds(number / rate))
            .Bind(keys => Framed(context.Number, (input, rate, keys), context));

    private Fin<Option<PartedFrame>> Framed(int number, (Picture Input, double Rate, Seq<UInt128> Keys) shot, EffectContext context)
        => from held in context.Ahead(number, None).BindFail(error => number == context.Number ? (State: (IEffect)this, shot.Input, Context: context) : error)
           from settings in ((Cutout)held.State).Parted(held.Input, held.Context)
           from before in context.Neighbor(number - 1)
           select settings.Map(parted => new PartedFrame(parted, held.Input) {
               Number = number,
               Key = shot.Keys[number],
               Earlier = earlier => Framed(earlier, shot, context).Bind(found => found.ToFin(Fault.Of(ImagingReason.Missing, (nameof(Matte), earlier))))
                   .Map(StreamFrame (frame) => frame with { Settings = frame.Settings with { Part = ForegroundPart.Coverage }, Passing = Some(PixelExtent.Single) }),
               Time = NodaTime.Duration.FromSeconds(number / shot.Rate),
               Interval = Some(NodaTime.Duration.FromSeconds(1d / shot.Rate)),
               Motion = before.Map(earlier => (held.Context.Motion(held.Input, earlier.Input), ShadingTypes.shading_motion_field_displacement((float)(-1d / shot.Rate)))),
           });
}

public sealed record ForegroundFilter(Picture Matte, Foreground Edge) : ImageFilter {
    public ForegroundPart Part { get; init; } = ForegroundPart.Cutout;
    public Option<Picture> Scene { get; init; }
    public Option<(Picture Cutout, Picture Backdrop)> Lit { get; init; }
}

[SmartEnum]
public sealed partial class ForegroundPart {
    public static readonly ForegroundPart Cutout = new();
    public static readonly ForegroundPart Subject = new();
    public static readonly ForegroundPart Backdrop = new();
    public static readonly ForegroundPart Coverage = new();
    public static readonly ForegroundPart Composed = new();
}

public sealed record PartedFrame(ForegroundFilter Settings, Picture Picture) : StreamFrame(Picture) {
    public Option<(Picture Vectors, shading_motion_field Field)> Motion { get; init; }
}
