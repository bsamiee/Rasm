using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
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
    [property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f), Usual(0d, 0.04d)] float Threshold = 2f / byte.MaxValue,
    [property: Unit(RatioUnit.DecimalFraction), Range(0f, 4f)] float Dither = 1f) : IEffect<Deband> {
    public static Deband Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));

    bool IEffect<Deband>.Idle => (float)Radius is 0f && Dither is 0f;

    public Option<EffectReach> Reach(EffectContext context) => context.Reads.Bind(reads => reads(Evened(new Picture.Frame(), context)).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Some(context.Replacement(Evened(input, context)));

    private Finishing.Debanding Evened(Picture input, EffectContext context)
        => new(input, (float)double.Min(Radius.Pixels(context.Canvas), int.Max(context.Canvas.Width, context.Canvas.Height)), Threshold, Dither) {
            Origin = context.Origin,
            Stored = context.Depth.Bind(static depth => depth.Levels).Map(static levels => 1f / levels.MaxCode).IfNone(1f / byte.MaxValue),
            Curve = context.Signal is Transfer.Linear ? context.Display.Encoding.Transfer : new Transfer.Linear(), Working = context.Working,
        };
}

public sealed record Defringe([property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float Amount = 1f) : IEffect<Defringe> {
    public static Defringe Default { get; } = new();
    public static Seq<EffectLook<Defringe>> Looks { get; } = [new("Purple", Default), new("Green", new Defringe { Hue = Angle.FromDegrees(120d) }), new("Every Hue", new Defringe { HueWidth = Angle.FromDegrees(180d) })];

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(6d));
    [Description("Stops across an edge that count as a full edge")]
    [Range(0.1f, 16f)] public float Contrast { get; init; } = 2f;
    public Angle Hue { get; init; } = Angle.FromDegrees(288d);
    [Description("Hues removed on each side"), Range(0d, double.Pi, MinimumIsExclusive = true)]
    public Angle HueWidth { get; init; } = Angle.FromDegrees(60d);

    public Option<EffectReach> Reach(EffectContext context) => context.Reads.Bind(reads => reads(Cleaned(context)).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Amount is 0f || (float)Radius is 0f ? Option<EffectResult>.None : Some<EffectResult>(new Picture.Filtered(input, Cleaned(context)));

    private ImageFilter.FringeRemoval Cleaned(EffectContext context)
        => new((float)Radius.Pixels(context.Canvas), Contrast, Amount, (float)Hue.Revolutions, (float)HueWidth.Revolutions, context.Working);
}

public closed record Dehaze : IEffect<Dehaze> {
    public sealed record Measured : Dehaze {
        [Description("How strongly the brightest, clearest air sets the color of the haze")]
        [Range(0f, 8f)] public float Selectivity { get; init; } = 1f;
        [Description("Share of the short side over which the air keeps its color")]
        [Range(0.01f, 1f)] public float Spread { get; init; } = 0.07f;
    }

    public sealed record Depth : Dehaze {
        [Description("Extinction coefficient per meter")]
        [Range(0f, float.MaxValue)] public float Density { get; init; } = 0.015f;
        public Unicolour Air { get; init; } = new(ColourSpace.RgbLinear, 1d);
        public ShortSideLength RefinementRadius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));
        [Range(float.Epsilon, 1f)] public float EdgeTolerance { get; init; } = 0.04f;
    }

    public static Dehaze Default { get; } = new Measured();
    public static Seq<EffectLook<Dehaze>> Looks { get; } = [new(nameof(Measured), Default), new(nameof(Depth), new Depth()), new("Mist", new Measured { Strength = -0.5f })];

    [Description("Share of the haze removed. Negative values add haze")]
    [Range(-1f, 1f)] public float Strength { get; init; } = 0.65f;
    [Range(float.Epsilon, 1f)] public float MinimumTransmission { get; init; } = 0.1f;
    [Description("Difference from the air's color below which a pixel is sky and keeps its light")]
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
            : from veil in this is Depth depth ? context.Required(PlaneRole.Depth).Map(distances => Some(context.Field(new ProceduralField.DepthVeil(distances, depth.Density)))) : Fin.Succ(Option<Picture>.None)
              let refined = veil.Map(plane => Refining(input, context).Fold(plane, static (held, filter) => new Picture.Filtered(held, filter)))
              from clearing in Clearing(refined, context).In(input, context)
              select Some<EffectResult>(new Picture.Filtered(input, clearing));

    [Description("The veil of a depth along the edges of the picture itself, in one channel")]
    private Option<ImageFilter.Guided> Refining(Picture input, EffectContext context)
        => this is Depth { EdgeTolerance: var tolerance, RefinementRadius: var width }
            && (int)double.Round(double.Min(int.Max(context.Canvas.Width, context.Canvas.Height), width.Pixels(context.Canvas)), MidpointRounding.ToEven) is > 0 and var radius
            ? Some(new ImageFilter.Guided(input, radius, tolerance, context.Working) { Scalar = true }) : None;

    private ImageFilter.LocalTone Clearing(Option<Picture> veil, EffectContext context)
        => new([], context.Working) {
            Haze = (this switch {
                Measured measured => new HazeRemoval(Strength) { Selectivity = measured.Selectivity, Spread = measured.Spread },
                Depth depth => new HazeRemoval(Strength, Some(context.Working.Linear(depth.Air).AsVector3())) { Veil = veil },
            }) with { MinimumTransmission = MinimumTransmission, AirTolerance = AirTolerance },
        };
}

[Description("Takes out the noise of a camera, a film or a scan, as strong as it is measured in the picture. Detail that stands out of it stays")]
public sealed record NoiseRemoval(
    [property: Description("Strength on light and dark, where 1 matches the measured noise")][property: Range(0f, 8f)] float Luminance = 1f,
    [property: Description("Strength on color, where 1 matches the measured noise")][property: Range(0f, 8f)] float Chroma = 2f) : IEffect<NoiseRemoval>, IDomains<NoiseRemoval> {
    public static NoiseRemoval Default { get; } = new();

    public static Seq<DomainRule<NoiseRemoval>> Domains { get; } = [
        .. Seq<Expression<Func<NoiseRemoval, float>>>(static state => state.Luminance, static state => state.Chroma)
            .Map(static strength => DomainRule.Of(strength, static _ => Scale.Free.Within(0d, 8d) with { Usual = Some((0d, 3d)) })),
    ];

    [Description("Halvings the noise is searched over. Coarse blotches need more")]
    [Range(1, 12)] public int Levels { get; init; } = 5;

    [Description("Light at which the picture stopped recording, so a clipped lamp tells nothing of the noise")]
    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public Option<float> Clipping { get; init; }

    [Description("Noise measured before, as of a camera at one sensitivity. Measured in each picture when unset")]
    public Option<NoiseProfile> Profile { get; init; }

    [Description("How strongly at each place, as more in the shadows than on a face")]
    public Coverage Strength { get; init; } = Coverage.Whole;

    private Option<NoiseProfile> Known => Profile.Filter(static held => !held.Sizes.IsEmpty);

    private float Clipped => Clipping.IfNone(float.PositiveInfinity);

    private ImageFilter.NoiseReduction Quieting => new(Luminance, Chroma, Levels) { Profile = Profile, Clipping = Clipped };

    public bool Idle => this is { Luminance: 0f, Chroma: 0f };

    public EffectNeeds Needs => Strength.Needs;

    public Option<EffectReach> Reach(EffectContext context)
        => from placed in Strength.Reach(context)
           from quiet in context.Reads.Bind(reads => reads(Quieting with { Profile = Known || Some(NoiseProfile.Even(Levels)) }).ToOption())
           select placed | quiet;

    public Option<Func<PixelReader, IRenderer, IO<NoiseRemoval>>> Measuring()
        => Known.IsSome ? None : Some<Func<PixelReader, IRenderer, IO<NoiseRemoval>>>((picture, renderer) =>
            NoiseProfile.Found(picture, renderer, Levels, Clipped).Map(found => this with { Profile = found || Profile }));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Strength.Plane(input, context).Map(placed => Some<EffectResult>(new Picture.Filtered(input, Quieting with { Strength = placed })));
}

[Description("Takes dust, a scratch or a thing in the way out of a picture and fills its place")]
public closed record Healing : IEffect<Healing> {
    [Description("Patches of the picture itself, which keep its grain, as a wall is mended with its own bricks")]
    public sealed record Matched : Healing {
        [Description("Distance a patch may lie away")] public ShortSideLength Reach { get; init; } = ShortSideLength.Create(0.1f);
        [Description("Direction of the courses patches are taken from, as of brick")] public Angle Course { get; init; } = Angle.Zero;
        [Description("Distance a patch may lie beside its own course. Everywhere within reach when unset")] public Option<ShortSideLength> Aside { get; init; }
        [Description("Pixels from the middle of a patch to its side")][Range(1, 4)] public int Radius { get; init; } = 3;
        [Description("How freely patches that fit less well are mixed in")][Range(0f, 16f), Usual(0.2d, 1d)] public float Spread { get; init; } = 0.5f;
        [Description("Rounds of search at each size")][Range(1, 8)] public int Rounds { get; init; } = 3;
        [Description("Where patches may be taken from")] public Coverage Source { get; init; } = Coverage.Whole;
        public int Seed { get; init; }
    }

    [Description("Another place of the picture, as a clone stamp takes it")]
    public sealed record Cloned([property: Description("Way to that place, right and down in short sides of the picture")] Vector2 Offset) : Healing;

    [Description("The same place in the frames before and after, moved onto this one, as behind a wire or a bird. The light around it where neither shows it")]
    public sealed record Recorded : Healing;

    [Description("The light around the place alone, for spots in smooth areas")]
    public sealed record Smoothed : Healing;

    private static readonly Coverage s_spot = new CoverageSource.Shape(ShapePrimitive.Default with { Width = ShortSideLength.Create(0.04f), Height = ShortSideLength.Create(0.04f) }, ShortSideLength.Create(0.004f));

    public static Healing Default { get; } = new Matched { Holes = Coverage.Dust, Reach = ShortSideLength.Create(0.02f) };

    public static Seq<EffectLook<Healing>> Looks { get; } = [
        new("Dust", Default), new("Negative", Default with { Holes = new CoverageSource.Dust { Dark = 0f } }), new("Film", new Recorded { Holes = new CoverageSource.Dust { Frames = true } }),
        new(nameof(Matched), new Matched()), new(nameof(Cloned), new Cloned(new Vector2(0.1f, 0f))), new(nameof(Recorded), new Recorded()), new(nameof(Smoothed), new Smoothed()),
    ];

    [Description("What is taken out")]
    public Coverage Holes { get; init; } = s_spot;

    [Description("Width across the widest place to fill. As wide as the shape or the dust it takes out when unset, and open for any other place")]
    public Option<ShortSideLength> Widest { get; init; }

    [Description("Where the grain of the picture arose, so grain from a darker place arrives as strong as it has to be")]
    public RepairStage Stage { get; init; } = RepairStage.Density;

    [Description("Strength of the grain laid where only the light around fills the place, 1 as strong as that of the picture")]
    [Range(0f, float.MaxValue), Usual(0d, 1d)] public float Grain { get; init; } = 1f;

    [Description("Noise measured before, as of a camera at one sensitivity, which that grain is drawn by. Measured in each picture when unset")]
    public Option<NoiseProfile> Noise { get; init; }

    private Option<NoiseProfile> Known => Noise.Filter(static held => !held.Sizes.IsEmpty);

    Option<Func<PixelReader, IRenderer, IO<Healing>>> IEffect<Healing>.Measuring()
        => Grain is 0f || Known.IsSome ? None : Some<Func<PixelReader, IRenderer, IO<Healing>>>((picture, renderer) =>
            NoiseProfile.Found(picture, renderer).Map(found => this with { Noise = found || Noise }));

    public EffectNeeds Needs => EffectNeeds.FromSettings(this) + (this is Recorded ? new EffectNeeds { Shot = true, Time = true } : EffectNeeds.None);

    [Description("A look that states a way to fill leaves the place a person chose")]
    public Healing Over(Healing held) => Holes == s_spot ? this with { Holes = held.Holes, Widest = held.Widest } : this;

    Option<EffectReach> IEffect<Healing>.Reach(EffectContext context)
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

    private ImageFilter.Repair Around(Picture place, EffectContext context)
        => new(new Picture.Positional(place, new PositionalOperation.Channels(place, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.InputRed))) {
            Stage = Stage, Widest = (Widest.Map(across => across.Pixels(context.Canvas)) || Holes.Across(context)).Map(static across => (float)across), Origin = context.Origin, Grain = Grain, Noise = Known,
        };

    [Description("The frame that is healed, with all it is to lose cut away, so another frame never takes that from it, and with the light around in its place, so motion is followed across it")]
    private Fin<(Picture Open, Picture Closed)> Lent(Picture light, EffectContext context)
        => Holes.Plane(light, context).Map(place => (
            Open: place.Fold(light, static (whole, plane) => new Picture.Positional(whole, new PositionalOperation.Channels(
                new Picture.Masked(whole, [
                    new Mask(MaskOperation.Multiply, MaskKey.Rising(PixelMeasure.Red, 0f, 1f / byte.MaxValue), Some(plane), Inverted: true),
                    new Mask(MaskOperation.Multiply, MaskKey.Alpha, None, Inverted: false),
                ]),
                ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceRed))),
            Closed: place.Fold(light, (whole, plane) => new Picture.Filtered(whole, Around(plane, context)))));

    private Fin<ImageFilter.Repair> Filled(Picture input, Picture place, Option<Picture> allowed, EffectContext context) {
        ImageFilter.Repair around = Around(place, context);
        return this switch {
            Matched matched => around with {
                Patches = new PatchSearch(Pixels(matched.Reach)) {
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

[Description("Undoes the blur of a lens out of focus or of a camera that shook")]
public closed record Deblurring : IEffect<Deblurring> {
    [Description("A lens out of focus by one radius all over")]
    public sealed record Focus : Deblurring {
        public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(4d));
        [Description("Opening of the lens and the errors that shape its blur")] public LensPupil Pupil { get; init; } = LensPupil.Round;
    }

    [Description("A camera that moved one way at an even pace")]
    public sealed record Shake : Deblurring {
        public ShortSideLength Length { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(12d));
        [Description("Way it moved, clockwise from the right")] public Angle Direction { get; init; } = Angle.Zero;
        [Description("Turn of the camera about the middle of the picture in that time, clockwise")][Range(-0.5d, 0.5d), Usual(-0.02d, 0.02d)] public Angle Turn { get; init; } = Angle.Zero;
    }

    [Description("A lens sharp in the middle and soft in the corners, as a curved field of focus leaves it")]
    public sealed record Corners : Deblurring {
        [Description("Deviation of the blur in the corners")][Range(0d, double.PositiveInfinity)] public ShortSideLength Deviation { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(2d));
    }

    [Description("A blur seen in the picture itself, as a cut around what became of one lamp or star")]
    public sealed record Pictured([property: Description("Picture of what became of one point of light, no more than 255 pixels a side")] Option<string> Path = default) : Deblurring, IDomains<Pictured> {
        [Description("Areas across the picture whose blurs lie side by side in that one, as a chart of lamps shows them")][Range(1, 64), Usual(1d, 9d)] public int Columns { get; init; } = 1;
        [Description("Areas down the picture")][Range(1, 64), Usual(1d, 9d)] public int Rows { get; init; } = 1;

        public static Seq<DomainRule<Pictured>> Domains { get; } = [DomainRule.Of(static (Pictured state) => state.Path, static _ => EffectFiles.Picture)];
    }

    public static Deblurring Default { get; } = new Focus();
    public static Seq<EffectLook<Deblurring>> Looks { get; } = [new(nameof(Focus), Default), new(nameof(Shake), new Shake()), new(nameof(Corners), new Corners())];

    [Description("Power of the noise against that of the picture. Detail the blur passed more weakly than this stays blurred")]
    [Range(0.000001f, 1f), Usual(0.001d, 0.01d)] public float Noise { get; init; } = 0.003f;

    [Description("Times the noise counts more in the finest detail")]
    [Range(0f, 1000f), Usual(0d, 60d)] public float Smoothness { get; init; } = 10f;

    [Description("How far a pixel may pass the light around it. 0 leaves no ringing and keeps points of light dim")]
    [Range(0f, 1000f), Usual(0.1d, 1d)] public float Overshoot { get; init; } = 0.5f;

    [Description("Light at which the picture stopped recording. Clipped light is then found from what it spread around itself")]
    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public Option<float> Clipping { get; init; }

    [Description("Rounds in which clipped light is found")]
    [Range(1, 16), Usual(3d, 5d)] public int Rounds { get; init; } = 4;

    [Description("Share of the lost detail that comes back at each place, as less in an empty sky")]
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

    [Description("The filter, and how many times smaller each way the picture has to be for a blur wider than it can undo. A picture blurred so widely holds no finer detail than that")]
    private Fin<(int Times, ImageFilter.Deblurred Filter)> Restoring(EffectContext context) {
        double across = this switch {
            Focus focus => 2d * focus.Radius.Pixels(context.Canvas) * focus.Pupil.Reach,
            Shake shake => shake.Length.Pixels(context.Canvas) + double.Abs((double)shake.Turn.Radians) * context.Canvas.Point(Vector2.One).Length() / 2d,
            Corners corners => corners.Deviation.Pixels(context.Canvas) * (ImageFilter.Deblurred.MostTaps - 1) / ImageFilter.Deblurred.MostDeviation,
            Pictured => 0d,
        };
        int times = int.Max(1, (int)double.Ceiling(across / (ImageFilter.Deblurred.MostTaps - 1)));
        return (this switch {
            Focus focus => new PointSpread.Bokeh(focus.Pupil, new Vector4((float)focus.Radius.Pixels(context.Canvas) / times)).Drawn(context.Canvas).Map(static Blur (spread) => spread),
            Shake shake => Fin.Succ<Blur>(new ShakenBlur((float)(shake.Length.Pixels(context.Canvas) / times) * new Vector2(float.Cos((float)shake.Direction.Radians), float.Sin((float)shake.Direction.Radians)), (float)shake.Turn.Radians)),
            Corners corners => Fin.Succ<Blur>(new CornerBlur((float)corners.Deviation.Pixels(context.Canvas) / times)),
            Pictured pictured => pictured.Path.ToFin(Fault.Of(ImagingReason.Missing, nameof(Pictured.Path))).Bind(context.Image).Map(frame => Picture.Of(frame, context.Encoding))
                .Map(Blur (spreads) => pictured is { Columns: 1, Rows: 1 } ? spreads : new BlurSheet(spreads, pictured.Columns, pictured.Rows)),
        }).Bind(blur => PixelExtent.Validated((context.Canvas.Width + times - 1) / times, (context.Canvas.Height + times - 1) / times).Map(whole => (times, new ImageFilter.Deblurred(blur) {
            Window = context.Window.Map(held => (whole, new Point(held.Origin.X / times, held.Origin.Y / times))),
            Noise = Noise, Smoothness = Smoothness, Overshoot = Overshoot, Clipping = Clipping.IfNone(float.PositiveInfinity), Rounds = Rounds,
        })));
    }
}

[Description("Cuts a subject out along its hair, frees its colors of what lay behind it, lights it again, and shows it before a picture, a color or nothing")]
public sealed record Cutout : IEffect<Cutout>, IDomains<Cutout> {
    public static Cutout Default { get; } = new();
    public static Cutout Clip { get; } = new() { Edge = Foreground.Clip };
    public static Cutout Sky { get; } = new() { Matte = Coverage.Sky, Edge = Foreground.Sky };
    public static Seq<DomainRule<Cutout>> Domains { get; } = [DomainRule.Of(static (Cutout state) => state.Backdrop, static _ => EffectFiles.Picture)];

    [Description("Share of each pixel the subject covers. A rough one serves where the edge is found from the picture")]
    public Coverage Matte { get; init; } = new CoverageSource.Subject();

    [Description("How the edge of the subject is found, how it holds in a clip, and how much light it takes from what stands behind it")]
    public Foreground Edge { get; init; } = Foreground.Hair;

    [Description("Picture behind the subject, cut and scaled to fill the frame")]
    public Option<string> Backdrop { get; init; }

    [Description("Color behind the subject and behind that picture")]
    public Option<Unicolour> Color { get; init; }

    [Description("Lamps that light the subject alone")]
    public Option<DepthRelight> Light { get; init; }

    private bool Steady => Edge.HalfLife > NodaTime.Duration.Zero;

    public EffectNeeds Needs => Matte.Needs + Light.Map(static light => light.Needs).IfNone(EffectNeeds.None) + new EffectNeeds { Images = Backdrop.ToSeq(), Time = Steady, Shot = Steady };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from scene in Behind(context)
           from shown in context.Shot.Filter(shot => Steady && context.Time.IsSome && !shot.Unstated && context.Number >= 0).Match(
               Some: shot => Streamed(input, shot.Rate, context).Bind(found => found.Traverse(frame => Shown(input, frame.Settings, parts => context.Field(frame with { Settings = parts }), scene, context)).As()),
               None: () => Parted(input, context).Bind(found => found.Traverse(settings => Shown(input, settings, parts => new Picture.Filtered(input, parts), scene, context)).As()))
           select shown.Map(static picture => (EffectResult)picture);

    private Fin<Option<Picture>> Behind(EffectContext context)
        => from image in Backdrop.Traverse(context.Image).As()
           from color in Color.Traverse(held => context.Table([held])).As()
           let grounds = color.Map(Picture (texel) => new Picture.Filtered(new Picture.Positional(texel, new PositionalOperation.AlphaConversion(AlphaConvention.Associated)), new ImageFilter.Scale(context.Extent, Resampling.Nearest))).ToSeq()
               + image.Map(frame => new PictureSequence(frame.Extent, 1d, _ => Picture.Of(frame, context.Encoding)).Covering(0, context.Extent)).ToSeq()
           select grounds.Head.Map(ground => grounds.Tail.Fold(ground, static (below, layer) => BlendingMode.Normal.Composite(below, layer, 1f, [])));

    private Fin<Option<ImageFilter.Foreground>> Parted(Picture input, EffectContext context) => Matte.Plane(input, context).Map(plane => plane.Map(matte => new ImageFilter.Foreground(matte, Edge)));

    [Description("The subject alone or before a scene, given a drawing of each of its parts")]
    private Fin<Picture> Shown(Picture input, ImageFilter.Foreground settings, Func<ImageFilter.Foreground, Picture> drawn, Option<Picture> scene, EffectContext context)
        => from lit in Light.Traverse(light => light.Over(drawn(settings with { Part = ForegroundPart.Subject }), context).Map(subject => drawn(settings).Recolored(subject.Opaque))).As()
           select scene.Match<Picture>(
               Some: behind => lit.Match<Picture>(
                   Some: cutout => new Picture.Filtered(input, settings with {
                       Part = ForegroundPart.Composed,
                       Scene = Some(behind),
                       Lit = Some((cutout, drawn(settings with { Part = ForegroundPart.Backdrop }))),
                   }),
                   None: () => drawn(settings with { Part = ForegroundPart.Composed, Scene = Some(behind) })),
               None: () => lit.IfNone(() => drawn(settings)));

    [Description("The frame of a shot that is drawn. One before it finds its coverage alone, which the next goes on from")]
    private Fin<Option<PartedFrame>> Streamed(Picture input, double rate, EffectContext context)
        => from keys in StreamFrame.Keys(context, [], context.Number + 1, number => NodaTime.Duration.FromSeconds(number / rate))
           from passing in PixelExtent.Validated(1, 1)
           from drawn in Framed(context.Number, (input, rate, keys, passing), context)
           select drawn;

    private Fin<Option<PartedFrame>> Framed(int number, (Picture Input, double Rate, Seq<UInt128> Keys, PixelExtent Passing) shot, EffectContext context)
        => from held in context.Ahead(number, None).BindFail(error => number == context.Number ? (State: (IEffect)this, shot.Input, Context: context) : error)
           from settings in ((Cutout)held.State).Parted(held.Input, held.Context)
           let before = context.Ahead(number - 1, None).ToOption().Filter(_ => number > 0)
           select settings.Map(parted => new PartedFrame(parted, held.Input) {
               Number = number,
               Key = shot.Keys[number],
               Earlier = earlier => Framed(earlier, shot, context).Bind(found => found.ToFin(Fault.Of(ImagingReason.Missing, (nameof(Matte), earlier))))
                   .Map(StreamFrame (frame) => frame with { Settings = frame.Settings with { Part = ForegroundPart.Coverage }, Passing = Some(shot.Passing) }),
               Time = NodaTime.Duration.FromSeconds(number / shot.Rate),
               Interval = Some(NodaTime.Duration.FromSeconds(1d / shot.Rate)),
               Motion = before.Map(earlier => (held.Context.Motion(held.Input, earlier.Input), ShadingTypes.shading_motion_field_displacement((float)(-1d / shot.Rate)))),
           });
}

[Description("Picture of a clip parted into its subject and what lies behind, whose edge goes on from the picture before")]
public sealed record PartedFrame(ImageFilter.Foreground Settings, Picture Picture) : StreamFrame(Picture) {
    [Description("Way from this picture to the one before, along which the edge is carried")]
    public Option<(Picture Vectors, shading_motion_field Field)> Motion { get; init; }
}

public closed record Finishing : ProceduralField {
    public sealed record Debanding(Picture Picture, float Radius, float Threshold, float Dither) : Finishing {
        [Description("One step of the code the picture is stored in, as a share of its whole range")]
        public float Stored { get; init; } = 1f / byte.MaxValue;

        [Description("Curve from the light of the picture to that code, linear for a picture that holds codes already")]
        public Transfer Curve { get; init; } = new Transfer.Linear();
        public Gamut Working { get; init; } = Gamut.StandardRgb;

        [Description("Place of this picture in the whole one, so a part of it takes the grain of the whole")]
        public Point Origin { get; init; }
    }

    public sealed record Antialiasing(Picture Picture, Option<Picture> Protection, Vector3 Luminance, bool Encoded, float Threshold, int Search) : Finishing;
    public sealed record EncodeGain(Picture Standard, Picture Alternate, GainMap Map, Gamut Gamut) : Finishing;
    public sealed record DecodeGain(Picture Standard, Picture Gain, GainMap Map, float Weight) : Finishing {
        [Description("Size of the whole picture, which the map lies over, and the first pixel of this part in it")]
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }
}
