using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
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
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Warping;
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

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Some(context.Replacement(new Finishing.Debanding(
            input, (float)double.Min(Radius.Pixels(context.Canvas), int.Max(context.Extent.Width, context.Extent.Height)), Threshold, Dither) {
            Stored = context.Depth.Bind(static depth => depth.Levels).Map(static levels => 1f / levels.MaxCode).IfNone(1f / byte.MaxValue),
            Curve = context.Signal is Transfer.Linear ? context.Display.Encoding.Transfer : new Transfer.Linear(), Working = context.Working,
        }));
}

public sealed record Defringe([property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float Amount = 1f) : IEffect<Defringe> {
    public static Defringe Default { get; } = new();
    public static Seq<EffectLook<Defringe>> Looks { get; } = [new("Purple", Default), new("Green", new Defringe { Hue = Angle.FromDegrees(120d) }), new("Every Hue", new Defringe { HueWidth = Angle.FromDegrees(180d) })];

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(6d));
    [Description("Stops across an edge that count as a full edge")]
    [Range(0.1f, 16f)] public float Contrast { get; init; } = 2f;
    public Angle Hue { get; init; } = Angle.FromDegrees(288d);
    [Description("Hues removed on each side")]
    public Angle HueWidth { get; init; } = Angle.FromDegrees(60d);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Amount is 0f || (float)Radius is 0f ? Option<EffectResult>.None
            : Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.FringeRemoval(
                (float)Radius.Pixels(context.Canvas), Contrast, Amount, (float)Hue.Revolutions, (float)HueWidth.Revolutions, context.Working)));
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

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        return this switch { { Strength: 0f } or Depth { Density: 0f } => Option<EffectResult>.None,
            Measured measured => Removed(new HazeRemoval(Strength) { Selectivity = measured.Selectivity, Spread = measured.Spread }),
            Depth depth =>
                from distances in context.Required(PlaneRole.Depth)
                let veil = context.Field(new ProceduralField.DepthVeil(distances, depth.Density))
                let radius = (int)double.Round(double.Min(int.Max(context.Extent.Width, context.Extent.Height), depth.RefinementRadius.Pixels(context.Canvas)), MidpointRounding.ToEven)
                from removed in Removed(new HazeRemoval(Strength, Some(context.Working.Linear(depth.Air).AsVector3())) {
                    Veil = Some(radius is 0 ? veil : new Picture.Filtered(veil, new ImageFilter.Guided(input, radius, depth.EdgeTolerance, context.Working) { Scalar = true })),
                })
                select removed,
        };

        Fin<Option<EffectResult>> Removed(HazeRemoval haze) => Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.LocalTone([], context.Working) {
            Haze = haze with { MinimumTransmission = MinimumTransmission, AirTolerance = AirTolerance },
        }));
    }
}

public sealed record DustRemoval(
    [property: Description("Stops a speck stands out before it counts")][property: Range(0f, 8f), Usual(0.1d, 2d)] float Threshold = 0.3f) : IEffect<DustRemoval> {
    public static DustRemoval Default { get; } = new();

    [Description("Half width of the largest speck or scratch")]
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(4d));
    [Description("Times the texture around it a speck has to stand out")]
    [Range(0f, 64f)] public float Isolation { get; init; } = 6f;
    [Range(0f, 1f)] public float Dark { get; init; } = 1f;
    [Range(0f, 1f)] public float Bright { get; init; } = 1f;

    [Description("Compares a frame of a shot with the one before and the one after it, moved onto it, and fills from them, so fine things of the scene stay and grain is real. A still needs this off")]
    public bool Frames { get; init; }

    public EffectNeeds Needs => Frames ? new EffectNeeds { Shot = true, Time = true } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        double radius = double.Round(Radius.Pixels(context.Canvas), MidpointRounding.ToEven);
        ImageFilter.Defects spots = new(Threshold, context.Working) { Spots = (float)radius, Isolation = Isolation, Dark = Dark, Bright = Bright, Reach = (float)(5d * radius) };
        Picture alone = Filled(spots, []);
        return radius is 0d || this is { Dark: 0f, Bright: 0f } ? Option<EffectResult>.None : Some<EffectResult>(Beside() switch {
            [] => alone,
            [var first, ..] frames => Filled(spots with { Frames = Some((Bound(first), Bound(frames[^1]))) }, frames.Map(static held => new RepairDonor(held.Frame, Recorded: true) {
                Motion = Some((held.Motion, ShadingTypes.motion_field_displacement(1f), 1f)),
            })),
        });

        Picture Filled(ImageFilter.Defects marks, Seq<RepairDonor> donors) => new Picture.Filtered(input, new ImageFilter.Repair(new Picture.Filtered(input, marks)) { Donors = donors });

        Seq<(Picture Frame, Picture Motion)> Beside()
            => Frames
                ? Seq(-1, 1).Choose(step => context.Ahead(context.Number + step, None).ToOption())
                    .Map(held => (Frame: held.Input, Motion: context.Field(new Reprojection.Flow(alone, held.Input, FlowSettings.Default)))).Strict()
                : [];

        Picture Bound((Picture Frame, Picture Motion) held)
            => BlendingMode.Normal.Composite(
                alone, held.Frame.Through(new Warp(new WarpMap.Offsets(held.Motion.Opaque, new Matrix4x4(Matrix3x2.CreateScale(1f / context.Extent.ShortSide)) with { M33 = 0f }))),
                1f, [new Mask(MaskOperation.Multiply, new MaskKey(imaging_measure.blue), Some(held.Motion), Inverted: false)]);
    }
}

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

    [Description("Noise measured once, as of a camera at one sensitivity or of a whole picture drawn in windows. Measured in each picture when unset")]
    public Option<NoiseProfile> Profile { get; init; }

    private ImageFilter Quieting => new ImageFilter.NoiseReduction(Luminance, Chroma, Levels) { Profile = Profile };

    public Option<EffectReach> Reach(EffectContext context) => context.Reads.Bind(reads => reads(Quieting).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this is { Luminance: 0f, Chroma: 0f } ? Option<EffectResult>.None : Some<EffectResult>(new Picture.Filtered(input, Quieting));
}

[Description("Takes something out of a picture and fills its place")]
public closed record Healing : IEffect<Healing> {
    [Description("Patches of the picture itself, as a wall is mended with its own bricks")]
    public sealed record Matched : Healing {
        [Description("Distance a patch may lie away")] public ShortSideLength Reach { get; init; } = ShortSideLength.Create(0.25f);
        [Description("Width of the widest place to fill")] public ShortSideLength Widest { get; init; } = ShortSideLength.Create(0.1f);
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

    [Description("The light around the place alone, for spots in smooth areas")]
    public sealed record Smoothed : Healing;

    public static Healing Default { get; } = new Matched();
    public static Seq<EffectLook<Healing>> Looks { get; } = [new(nameof(Matched), Default), new(nameof(Cloned), new Cloned(new Vector2(0.1f, 0f))), new(nameof(Smoothed), new Smoothed())];

    [Description("What is taken out")]
    public Coverage Holes { get; init; } = new CoverageSource.Shape(ShapePrimitive.Default with { Width = ShortSideLength.Create(0.04f), Height = ShortSideLength.Create(0.04f) }, ShortSideLength.Create(0.004f));

    [Description("Where the grain of the picture arose, so grain from a darker place arrives as strong as it has to be")]
    public RepairStage Stage { get; init; } = RepairStage.Density;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        return from place in Holes.Plane(input, context)
               from allowed in this is Matched { Source: var source } ? source.Plane(input, context) : Fin.Succ(Option<Picture>.None)
               select place.Map(EffectResult (plane) => new Picture.Filtered(input, Filled(new ImageFilter.Repair(Marked(plane)) { Stage = Stage }, allowed)));

        ImageFilter Filled(ImageFilter.Repair repair, Option<Picture> allowed)
            => this switch {
                Matched matched => repair with {
                    Patches = new PatchSearch(Pixels(matched.Reach), Pixels(matched.Widest)) {
                        Course = matched.Course, Aside = matched.Aside.Map(Pixels), Radius = matched.Radius, Spread = matched.Spread, Rounds = matched.Rounds, Within = allowed,
                        Seed = unchecked((uint)matched.Seed),
                    },
                },
                Cloned cloned => repair with { Donors = [new RepairDonor(input, Recorded: false) { Offset = Vector2.Round(cloned.Offset * context.Canvas.ShortSide) }] },
                Smoothed => repair,
            };

        float Pixels(ShortSideLength length) => (float)length.Pixels(context.Canvas);

        static Picture Marked(Picture plane)
            => new Picture.Positional(plane, new PositionalOperation.Channels(plane, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.InputRed));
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
    }

    [Description("A blur seen in the picture itself, as a cut around what became of one lamp or star")]
    public sealed record Pictured([property: Description("Picture of what became of one point of light, no more than 255 pixels a side")] Option<string> Path = default) : Deblurring, IDomains<Pictured> {
        public static Seq<DomainRule<Pictured>> Domains { get; } = [DomainRule.Of(static (Pictured state) => state.Path, static _ => EffectFiles.Picture)];
    }

    public static Deblurring Default { get; } = new Focus();
    public static Seq<EffectLook<Deblurring>> Looks { get; } = [new(nameof(Focus), Default), new(nameof(Shake), new Shake())];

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

    public bool Idle => this is Focus { Radius: var radius } ? (float)radius is 0f : this is Shake { Length: var length } ? (float)length is 0f : this is Pictured { Path.IsNone: true };

    public EffectNeeds Needs => this is Pictured { Path: var path } ? new EffectNeeds { Images = path.ToSeq() } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from spread in this switch {
            Focus focus => new PointSpread.Bokeh(focus.Pupil, new Vector4((float)focus.Radius.Pixels(context.Canvas))).Drawn(context.Extent),
            Shake shake => PointSpread.Shaken((float)shake.Length.Pixels(context.Canvas) * new Vector2(float.Cos((float)shake.Direction.Radians), float.Sin((float)shake.Direction.Radians))),
            Pictured { Path: var path } => path.ToFin(Fault.Of(ImagingReason.Missing, nameof(Pictured.Path))).Bind(context.Image).Map(frame => Picture.Of(frame, context.Encoding)),
        }
           select Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.Deblurred(spread) {
               Noise = Noise, Smoothness = Smoothness, Overshoot = Overshoot, Clipping = Clipping.IfNone(float.PositiveInfinity), Rounds = Rounds,
           }));
}

[Description("Cuts a subject out along its hair, frees its colors of what lay behind it, and shows it over a picture, a color or nothing")]
public sealed record Cutout : IEffect<Cutout>, IDomains<Cutout> {
    public static Cutout Default { get; } = new();
    public static Seq<DomainRule<Cutout>> Domains { get; } = [DomainRule.Of(static (Cutout state) => state.Backdrop, static _ => EffectFiles.Picture)];

    [Description("Share of each pixel the subject covers")]
    public Coverage Matte { get; init; } = new CoverageSource.Subject();

    [Description("Picture behind the subject, cut and scaled to fill the frame")]
    public Option<string> Backdrop { get; init; }

    [Description("Color behind the subject and behind that picture")]
    public Option<Unicolour> Color { get; init; }

    [Description("Weight that keeps colors even where the matte is flat")]
    [Range(0f, 1f), Usual(0.001d, 0.02d)] public float Smoothness { get; init; } = 0.005f;

    [Description("How much closer the colors follow where the matte changes")]
    [Range(0f, 100f), Usual(0.05d, 2d)] public float EdgeWeight { get; init; } = 0.1f;

    [Description("Rounds of the estimate at each size")]
    [Range(1, 64), Usual(1d, 4d)] public int Sweeps { get; init; } = 3;

    public EffectNeeds Needs => Matte.Needs + new EffectNeeds { Images = Backdrop.ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from matte in Matte.Plane(input, context)
           from image in Backdrop.Traverse(context.Image).As()
           from color in Color.Traverse(held => context.Table([held])).As()
           let grounds = color.Map(Picture (texel) => new Picture.Filtered(texel, new ImageFilter.Scale(context.Extent, Sampling.Nearest))).ToSeq()
               + image.Map(frame => new PictureSequence(frame.Extent, 1d, _ => Picture.Of(frame, context.Encoding)).Covering(0, context.Extent)).ToSeq()
           select matte.Map(plane => {
               Picture subject = new Picture.Filtered(input, new ImageFilter.Foreground(plane, Smoothness, EdgeWeight, Sweeps));
               return (EffectResult)grounds.Add(subject).Reduce(static (ground, layer) => BlendingMode.Normal.Composite(ground, layer, 1f, []));
           });
}

public closed record Finishing : ProceduralField {
    public sealed record Debanding(Picture Picture, float Radius, float Threshold, float Dither) : Finishing {
        [Description("One step of the code the picture is stored in, as a share of its whole range")]
        public float Stored { get; init; } = 1f / byte.MaxValue;

        [Description("Curve from the light of the picture to that code, linear for a picture that holds codes already")]
        public Transfer Curve { get; init; } = new Transfer.Linear();
        public Gamut Working { get; init; } = Gamut.StandardRgb;
    }

    public sealed record Antialiasing(Picture Picture, Option<Picture> Protection, Vector3 Luminance, bool Encoded, float Threshold, int Search) : Finishing;
    public sealed record EncodeGain(Picture Standard, Picture Alternate, GainMap Map, Gamut Gamut) : Finishing;
    public sealed record DecodeGain(Picture Standard, Picture Gain, GainMap Map, float Weight) : Finishing;
}
