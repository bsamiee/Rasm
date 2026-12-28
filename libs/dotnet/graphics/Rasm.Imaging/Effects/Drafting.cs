using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Drafting : ProceduralField {
    public sealed record SurfaceMarks(Camera Camera, PixelPass Positions, Seq<SurfaceMark> Marks, MarkPaper Paper) : Drafting {
        public Option<PixelPass> NormalMap { get; init; }

        [Description("Picture whose tone sets the ink, with what counts of its red, green and blue and the tones that take no ink and all of it")]
        public Option<(PixelPass Picture, Vector3 Weights, LevelRange Range)> Tone { get; init; }

        [Description("Power of the eye that spaces the tones between")]
        public float Gamma { get; init; } = 1f;
        public Vector4 Ground { get; init; }

        [Description("Color and width in pixels of a line along the edge of the marked surface")]
        public Option<(Vector4 Color, int Width)> Outline { get; init; }

        [Description("Distance from the eye at which marks have faded")]
        public Option<UnitsNet.Length> Reach { get; init; }
        public uint Seed { get; init; }
    }

    public sealed record Bands(
        PixelPass Scalar, ChannelSource Channel, Isolines Contours, float LineWidth, float IndexWidth, RampTable Ramp, Vector4 Ink, Option<PixelPass> LabelMask = default) : Drafting;
}

[SmartEnum<uint>]
public sealed partial class MarkProjection {
    public static readonly MarkProjection Model = new(0u);
    public static readonly MarkProjection Plane = new(1u);
    public static readonly MarkProjection Screen = new(2u);
}

[Description("Where marks lie and how large a unit of their pattern is")]
public sealed record MarkPaper(MarkProjection Projection) {
    public Vector3 Origin { get; init; }
    public Vector3 Across { get; init; } = Vector3.UnitX;
    public Vector3 Up { get; init; } = Vector3.UnitY;

    [Description("Length of a unit of the pattern in meters, or in pixels on the screen")]
    public float Unit { get; init; } = 1f;

    [Description("Pixels below which a unit grows by its next step, with zero keeping one size")]
    public float Least { get; init; }

    [Range(2, int.MaxValue)] public int Growth { get; init; } = 2;

    [Description("Most steps a unit grows by, with none growing as far as the view asks")]
    public Option<uint> Steps { get; init; }

    [Range(0f, 1f)] public float Aspect { get; init; } = 0.2f;

    [Description("Sharpness with which one plane gives way to the next, with zero using only the strongest projection")]
    public float Sharpness { get; init; }

    [Description("Units of the pattern over which an edge of a mark fades")]
    public float Softness { get; init; }

    public static MarkPaper Spaced(float pixels) => new(MarkProjection.Model) { Unit = 1e-6f, Least = pixels };
}

[Description("Parallel lines, dashes, dots or strokes, with lengths in units of their pattern and widths as shares of their spacing")]
public sealed record HatchLines(UnitsNet.Angle Angle, [property: Range(0f, 1.414214f)] float Width) {
    public Vector2 Origin { get; init; }

    [Description("Numbers of the line and of the repeat at the origin, so a pattern started again nearer keeps its strays")]
    public (int Line, int Repeat) First { get; init; }

    public float Spacing { get; init; } = 1f;

    [Description("Way along the line by which each next one begins later")]
    public float Shift { get; init; }

    [Description("Width in pixels at every distance, with zero taking the share of the spacing")]
    public float Pen { get; init; }

    [Range(0f, 0.5f)] public float Wander { get; init; }
    public float Wave { get; init; } = 2f;

    [Description("Lengths that repeat along each line, drawn above zero, left open below zero and a round dot at zero")]
    public Seq<float> Dashes { get; init; }

    [Description("Longest loose stroke in spacings, with zero drawing lines without ends")]
    [Range(0f, 256f)] public float Length { get; init; }

    [Range(0f, 1f)] public float Onset { get; init; }
    [Range(0f, 2f)] public float Full { get; init; } = 1f;
    [Range(0f, 1f)] public float Breaking { get; init; }
    [Range(0f, 1f)] public float Jitter { get; init; }
    [Range(0f, 1f)] public float Shortening { get; init; }
    [Range(0f, 1f)] public float Thinning { get; init; }

    [Description("Share of the spacing in which a whole row of strokes lies away from its place")][Range(0f, 1f)] public float Unevenness { get; init; }
    [Description("Farthest a stroke turns away from its row to either side")] public UnitsNet.Angle Leaning { get; init; } = UnitsNet.Angle.Zero;
    [Description("Share of its width a stroke has where it begins and where it ends")] public Vector2 Pressure { get; init; }
    [Description("Share of its length over which a stroke gains its full width, and over which it loses it")] public Vector2 Taper { get; init; }
}

[Description("Lines in one ink, on every surface or on those of one material and one cutting plane")]
public sealed record SurfaceMark(HatchLines Lines, Vector4 Ink) {
    public Option<uint> Material { get; init; }

    [Description("Cutting plane counted from one, with zero for surfaces no plane opened")]
    public Option<uint> Cut { get; init; }
}

public closed record SurfacePrint : IEffect<SurfacePrint>, IDomains<SurfacePrint> {
    public sealed record Hatch(
        [property: Range(0f, 0.45f)] float Wobble = 0.1f,
        [property: Range(0f, 0.5f)] float Width = 0.34f,
        [property: Range(0f, 1f)] float CrossThreshold = 0.52f,
        [property: Range(0f, 1f)] float CrossSoftness = 0.22f) : SurfacePrint;

    public sealed record Dots(
        [property: Range(0f, float.MaxValue)] float Contrast = 1f,
        [property: Range(0f, 0.707107f)] float Radius = 0.48f) : SurfacePrint;

    public sealed record Strokes(
        [property: Description("Longest stroke in spacings")][property: Range(0f, 14f)] float Length = 6f,
        [property: Range(0f, 0.5f)] float Width = 0.2f,
        [property: Range(0f, 1f)] float Jitter = 0.6f,
        [property: Range(0f, 1f)] float Shortening = 0.4f,
        [property: Range(0f, 1f)] float Thinning = 0.3f,
        [property: Range(0f, 1f)] float Taper = 0.4f,
        [property: Range(0f, 1f)] float CrossThreshold = 0.5f,
        [property: Range(0f, 1f)] float CrossSoftness = 0.3f) : SurfacePrint;

    public static SurfacePrint Default { get; } = new Hatch();
    public static Seq<EffectLook<SurfacePrint>> Looks { get; } = [new(nameof(Hatch), Default), new(nameof(Dots), new Dots()), new(nameof(Strokes), new Strokes())];

    public static Seq<DomainRule<SurfacePrint>> Domains { get; } = [
        DomainRule.Of(static (SurfacePrint state) => state.Angle, static _ => Scale.Angle with { Curve = new ScaleCurve.Periodic(double.Tau) }),
        DomainRule.Of(static (SurfacePrint state) => state.Spacing, static _ => Scale.Free.Above(0d) with { Usual = Some((0.002d, 0.03d)) }),
    ];

    [Description("Spacing between marks as a share of the shorter frame edge")]
    public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));

    public UnitsNet.Angle Angle { get; init; } = UnitsNet.Angle.FromDegrees(45d);
    public Unicolour Paper { get; init; } = Css.White;
    public Unicolour Ink { get; init; } = Css.Black;

    [Description("Sharpness of triplanar blending, with zero using only the strongest projection")]
    public float ProjectionSharpness { get; init; } = 4f;
    [Description("Gamma of light before converting it to mark density")]
    public float ToneGamma { get; init; } = 2.2f;
    [Description("Minimum projected aspect when choosing the mark scale")]
    public Option<Fraction> MinimumProjectionAspect { get; init; }

    public EffectNeeds Needs => new() { Guides = [GuideRole.Depth], OptionalGuides = [GuideRole.Normal] };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => context.Surface.Map(surface => Some(context.Layer(
            new Drafting.SurfaceMarks(surface.Camera, surface.Positions, Lines.Map(lines => new SurfaceMark(lines, context.Working.Linear(Ink))),
                MarkPaper.Spaced(float.Max(1f, (float)Spacing.Pixels(context.Extent))) with {
                    Sharpness = ProjectionSharpness,
                    Aspect = MinimumProjectionAspect.Map(static aspect => (float)aspect).IfNone(0.2f),
                }) {
                NormalMap = context.Guide(GuideRole.Normal),
                Tone = Some((context.Decoded(input), context.Working.Luminance, new LevelRange(1f, 0f))),
                Gamma = ToneGamma,
                Ground = context.Working.Linear(Paper),
            },
            context.Encoded)));

    private Seq<HatchLines> Lines
        => this switch {
            Hatch hatch => Crossed(new HatchLines(Angle, 2f * hatch.Width) { Wander = hatch.Wobble }, hatch.CrossThreshold, hatch.CrossSoftness),
            Dots dots => [
                new HatchLines(Angle, 2f * dots.Radius) {
                    Dashes = [0f, -1f], Onset = 0.5f - 0.5f / float.Max(dots.Contrast, 1e-6f), Full = 0.5f + 0.5f / float.Max(dots.Contrast, 1e-6f),
                },
            ],
            Strokes strokes => Crossed(new HatchLines(Angle, 2f * strokes.Width) {
                Length = strokes.Length, Jitter = strokes.Jitter, Shortening = strokes.Shortening, Thinning = strokes.Thinning, Taper = new Vector2(0.5f * strokes.Taper),
            }, strokes.CrossThreshold, strokes.CrossSoftness),
        };

    private static Seq<HatchLines> Crossed(HatchLines lines, float threshold, float softness)
        => [lines, lines with { Angle = lines.Angle + UnitsNet.Angle.FromDegrees(90d), Onset = threshold, Full = threshold + softness }];
}

[SmartEnum]
public sealed partial class IsolineSource {
    public static readonly IsolineSource Luminance = new();
    public static readonly IsolineSource Elevation = new();
}

public sealed record Isolines(
    [property: Description("Level interval in meters for elevation or linear light for luminance")][property: Range(0f,
        float.MaxValue, MinimumIsExclusive = true)] float Interval = 0.1f,
    [property: Range(1, int.MaxValue)] int IndexEvery = 5,
    [property: Range(0f, 1f)] float BandFill = 0.5f) : IEffect<Isolines>, IDomains<Isolines> {
    public static Seq<DomainRule<Isolines>> Domains { get; } = [
        DomainRule.Of(static (Isolines state) => state.Interval, static _ => Scale.Free.Above(0d) with { Usual = Some((0.05d, 5d)) }),
    ];

    public static Isolines Default { get; } = new(Interval: 1f) {
        Range = new LevelRange(-10f, 10f),
        Ramp = Ramps.Sampled(static at => new Unicolour(ColourSpace.Rgb, 0.88d, 0.9d, 0.84d, 0.18d + 0.32d * (float)at), 0f, 1f),
        Ink = new Unicolour(ColourSpace.Rgb, 0.14d, 0.11d, 0.08d, 0.75d),
    };

    public static Seq<EffectLook<Isolines>> Looks { get; } = [
        new(nameof(IsolineSource.Luminance), new Isolines { Source = IsolineSource.Luminance }),
        new(nameof(IsolineSource.Elevation), Default),
    ];

    public ShortSideLength LineWidth { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1.6d));
    public ShortSideLength IndexWidth { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(3.2d));
    public IsolineSource Source { get; init; } = IsolineSource.Elevation;
    public LevelRange Range { get; init; } = new(0f, 1f);
    public float Origin { get; init; }
    public ColorRamp Ramp { get; init; } = Ramps.Grayscale;
    public Unicolour Ink { get; init; } = Css.Black;

    public EffectNeeds Needs => Source == IsolineSource.Elevation ? new() { Guides = [GuideRole.Depth] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from field in Source.Switch((Picture: input, Context: context),
               luminance: static held => Luminance(held.Picture, held.Context),
               elevation: static held => Elevation(held.Context))
           from ramp in context.Ramp(Ramp)
           select Some(context.Layer(
               new Drafting.Bands(
                   field.Scalar, field.Channel, this,
                   (float)LineWidth.Pixels(context.Extent), (float)IndexWidth.Pixels(context.Extent),
                   ramp, context.Working.Linear(Ink)),
               context.Encoded));

    private static Fin<(PixelPass Scalar, ChannelSource Channel)> Luminance(PixelPass input, EffectContext context)
        => (new PixelPass.Positional(
            new PixelPass.Point(context.Decoded(input), new ColorTransform.Affine(Gamut.Columns(rgb => new Vector3(Vector3.Dot(rgb, context.Working.Luminance))))),
            new PositionalOperation.Unpremultiply()), ChannelSource.InputRed);

    private static Fin<(PixelPass Scalar, ChannelSource Channel)> Elevation(EffectContext context)
        => context.Surface.Map(static (PixelPass Scalar, ChannelSource Channel) (surface) => (surface.Positions, ChannelSource.InputBlue));
}
