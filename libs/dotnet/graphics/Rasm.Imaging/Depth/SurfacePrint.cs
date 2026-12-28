using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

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
        [property: Range(0f, 1f)] float CrossSoftness = 0.3f) : SurfacePrint {
        [Description("Share of its width a stroke has where it begins and where it ends, zero for a point")]
        [Range(0f, 1f)] public (float Start, float End) Pressure { get; init; }

        [Description("Farthest a stroke turns away from its row to either side")]
        [Range(0d, 0.5d), Usual(0d, 0.05d)] public UnitsNet.Angle Leaning { get; init; } = UnitsNet.Angle.Zero;

        [Description("Share of the spacing in which a whole row lies away from its place")]
        [Range(0f, 1f)] public float Unevenness { get; init; }

        [Description("Darkness below which strokes shorten too, so they break into dashes and dots in the light")]
        [Range(0f, 1f)] public float Breaking { get; init; }
    }

    public static SurfacePrint Default { get; } = new Hatch();
    public static Seq<EffectLook<SurfacePrint>> Looks { get; } = [
        new(nameof(Hatch), Default), new(nameof(Dots), new Dots()), new(nameof(Strokes), new Strokes()),
        new("Pencil", new Strokes(Length: 9f, Thinning: 0.5f, Taper: 0.7f) { Pressure = (0.35f, 0f), Leaning = UnitsNet.Angle.FromDegrees(2.5d), Unevenness = 0.5f, Breaking = 0.35f }),
    ];

    public static Seq<DomainRule<SurfacePrint>> Domains { get; } = [
        DomainRule.Of(static (SurfacePrint state) => state.Angle, static _ => Scale.Angle with { Curve = new ScaleCurve.Periodic(double.Tau) }),
    ];

    [Description("Spacing between marks as a share of the shorter frame edge")]
    [Range(0d, double.PositiveInfinity), Usual(0.002d, 0.03d)] public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));

    [Description("Spacing on the model itself, which marks keep as the view comes closer. Without one they stay as far apart in the picture from every distance")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true), Usual(0.001d, 0.5d)] public Option<UnitsNet.Length> Pitch { get; init; }

    [Description("Times the spacing may double as the view moves away, with none for as many as keep marks apart in the picture")]
    [Range(0, 100)] public Option<int> Doublings { get; init; }

    public UnitsNet.Angle Angle { get; init; } = UnitsNet.Angle.FromDegrees(45d);
    public Unicolour Paper { get; init; } = Css.White;
    public Unicolour Ink { get; init; } = Css.Black;

    [Description("Sharpness of triplanar blending, with zero using only the strongest projection")]
    public float ProjectionSharpness { get; init; } = 4f;
    [Description("Gamma of light before converting it to mark density")]
    public float ToneGamma { get; init; } = 2.2f;
    [Description("Minimum projected aspect when choosing the mark scale")]
    public Option<Fraction> MinimumProjectionAspect { get; init; }

    public EffectNeeds Needs => new() { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Surface.Map(surface => Some(context.Layer(
            new Drafting.SurfaceMarks(surface, Lines.Map(lines => new SurfaceMark(lines, context.Working.Linear(Ink))), Paced(MarkPaper.Spaced(float.Max(1f, (float)Spacing.Pixels(context.Canvas))))) {
                Tone = Some((context.Decoded(input), context.Working.Luminance, new LevelRange(1f, 0f))),
                Gamma = ToneGamma,
                Ground = context.Working.Linear(Paper),
            },
            context.Encoded)));

    private MarkPaper Paced(MarkPaper.Model paper)
        => paper with {
            Sharpness = ProjectionSharpness,
            Aspect = MinimumProjectionAspect.Map(static aspect => (float)aspect).IfNone(0.2f),
            Unit = Pitch.Map(static pitch => (float)pitch.Meters).IfNone(paper.Unit),
            Steps = Pitch.Bind(_ => Doublings).Map(static count => (uint)count),
        };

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
                Pressure = new Vector2(strokes.Pressure.Start, strokes.Pressure.End), Leaning = strokes.Leaning, Unevenness = strokes.Unevenness, Breaking = strokes.Breaking,
            }, strokes.CrossThreshold, strokes.CrossSoftness),
        };

    private static Seq<HatchLines> Crossed(HatchLines lines, float threshold, float softness)
        => [lines, lines with { Angle = lines.Angle + UnitsNet.Angle.FromDegrees(90d), Onset = threshold, Full = threshold + softness }];
}
