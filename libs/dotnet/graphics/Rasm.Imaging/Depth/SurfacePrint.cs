using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Parallel lines, dashes, dots or strokes in one ink, with lengths in spacings of the print and widths as shares of their own spacing")]
public sealed record SurfaceMark([property: Description("Turn from the direction of the print")] Angle Angle, [property: Range(0f, 1.414214f)] float Width) {
    public Vector2 Origin { get; init; }
    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public float Spacing { get; init; } = 1f;

    [Description("Way along the line by which each next one begins later")]
    public float Shift { get; init; }

    [Description("Width on paper at every distance and scale, zero for the share of the spacing")]
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Pen { get; init; } = UnitsNet.Length.Zero;

    [Description("Share of the spacing a line strays to a side")]
    [Range(0f, 0.5f)] public float Wander { get; init; }

    [Description("Spacings along a line from one stray to the next")]
    [Range(0f, float.MaxValue), Usual(1d, 16d)] public float Wave { get; init; } = 2f;

    [Description("Lengths that repeat along each line, drawn above zero, left open below zero and a round dot at zero. Six of them at most")]
    public Seq<float> Dashes { get; init; }

    [Description("Longest loose stroke in spacings, zero for lines without ends")]
    [Range(0f, 256f), Usual(0d, 14d)] public float Length { get; init; }

    [Description("Darkness the marks begin at")]
    [Range(0f, 1f)] public float Onset { get; init; }

    [Description("Darkness they reach their full width at")]
    [Range(0f, 2f)] public float Full { get; init; } = 1f;

    [Description("Darkness below which strokes shorten too, so they break into dashes and dots in the light")]
    [Range(0f, 1f)] public float Breaking { get; init; }

    [Description("Share of its cell in which a stroke lies away from the middle")]
    [Range(0f, 1f)] public float Jitter { get; init; }

    [Description("Share of the length the shortest strokes lack")]
    [Range(0f, 1f)] public float Shortening { get; init; }

    [Description("Share of the width the thinnest strokes lack")]
    [Range(0f, 1f)] public float Thinning { get; init; }

    [Description("Share of the spacing in which a whole row of strokes lies away from its place")]
    [Range(0f, 1f)] public float Unevenness { get; init; }

    [Description("Farthest a stroke turns away from its row to either side")]
    [Range(0d, 0.5d), Usual(0d, 0.05d)] public Angle Leaning { get; init; } = Angle.Zero;

    [Description("Share of its width a stroke has where it begins and where it ends, zero for a point")]
    [Range(0f, 1f)] public (float Start, float End) Pressure { get; init; }

    [Description("Share of its length over which a stroke gains its full width, and over which it loses it")]
    [Range(0f, 1f)] public (float Start, float End) Taper { get; init; }

    [Description("Ink of these marks in place of that of the print")]
    public Option<Unicolour> Ink { get; init; }

    [Description("Number of the material marked, which the identities of the surface state. Without one every material is")]
    public Option<uint> Material { get; init; }

    [Description("Cutting plane whose faces are marked, counted from one, with zero for surfaces no plane opened. Without one all are")]
    public Option<uint> Cut { get; init; }

    internal Seq<SurfaceMark> Crossed(float onset, float full) => [this, this with { Angle = Angle + Angle.FromDegrees(90d), Onset = onset, Full = full }];
}

[Description("What marks lie on")]
public closed record MarkSheet {
    [Description("The surfaces of a model, each under the plane of the sheet it faces most, as the floors and walls of a building")]
    public sealed record Model(ScenePlane Plane) : MarkSheet {
        [Description("Power by which one plane gives way to the next on a turning surface, zero to change at once")]
        [Range(0f, float.MaxValue), Usual(0d, 16d)] public float Sharpness { get; init; } = 4f;

        [Description("Plane of each cut, in the order the identities of the surface count them. The faces it opened are marked on it")]
        public Seq<ScenePlane> Cuts { get; init; }
    }

    [Description("One plane, seen straight on through every surface")]
    public sealed record Flat(ScenePlane Plane) : MarkSheet {
        [Description("Lies in the scene as a ground without an end, behind the surfaces in front of it")]
        public bool Grounded { get; init; }
    }

    [Description("The picture, whose marks stay in place as the model turns")]
    public sealed record Screen : MarkSheet;
}

[Description("Hatches, dots or strokes on the surfaces of a scene, as dark as the picture of them")]
public sealed record SurfacePrint(
    [property: Description("Marks in the order they are drawn")] Seq<SurfaceMark> Marks) : IEffect<SurfacePrint>, IDomains<SurfacePrint> {
    // --- [HANDS]

    public static SurfacePrint Default { get; } = new(new SurfaceMark(Angle.Zero, 0.68f) { Wander = 0.1f }.Crossed(onset: 0.52f, full: 0.74f));
    public static SurfacePrint Dots { get; } = new([new SurfaceMark(Angle.Zero, 0.96f) { Dashes = [0f, -1f] }]);
    public static SurfacePrint Strokes { get; } = new(new SurfaceMark(Angle.Zero, 0.4f) {
        Length = 6f, Jitter = 0.6f, Shortening = 0.4f, Thinning = 0.3f, Taper = (0.2f, 0.2f),
    }.Crossed(onset: 0.5f, full: 0.8f));
    public static SurfacePrint Pencil { get; } = new(new SurfaceMark(Angle.Zero, 0.4f) {
        Length = 9f, Jitter = 0.6f, Shortening = 0.4f, Thinning = 0.5f, Taper = (0.35f, 0.35f), Pressure = (0.35f, 0f), Leaning = Angle.FromDegrees(2.5d), Unevenness = 0.5f, Breaking = 0.35f,
    }.Crossed(onset: 0.5f, full: 0.8f));

    public static Seq<EffectLook<SurfacePrint>> Looks { get; } = [
        new("Hatch", Default), new(nameof(Dots), Dots), new(nameof(Strokes), Strokes), new(nameof(Pencil), Pencil),
    ];

    public static Seq<DomainRule<SurfacePrint>> Domains { get; } = [
        DomainRule.Of(static (SurfacePrint state) => state.Angle, static _ => Scale.Angle with { Curve = new ScaleCurve.Periodic(double.Tau) }),
    ];

    // --- [SPACING]

    [Description("Least spacing in the picture")]
    [Range(0d, double.PositiveInfinity), Usual(0.002d, 0.03d)] public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));

    [Description("Spacing on the model itself, which marks keep as the view comes closer. Without one they stay as far apart in the picture from every distance")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true), Usual(0.001d, 0.5d)] public Option<UnitsNet.Length> Pitch { get; init; }

    [Description("Times that spacing may grow as the view moves away, none for as many as keep marks apart in the picture")]
    [Range(0, 100)] public Option<int> Steps { get; init; }

    [Description("Whole number it grows by each time, so that lines stay where they are")]
    [Range(2, 1024), Usual(2d, 10d)] public int Growth { get; init; } = 2;

    [Description("Least share of the wider step across a pixel the narrower one counts for, so marks stay apart at a glancing angle")]
    [Range(0f, 1f), Usual(0.1d, 0.5d)] public float Aspect { get; init; } = 0.2f;

    // --- [INK]

    public Angle Angle { get; init; } = Angle.FromDegrees(45d);
    public MarkSheet Sheet { get; init; } = new MarkSheet.Model(ScenePlane.Level);
    public Unicolour Paper { get; init; } = Css.White;
    public Unicolour Ink { get; init; } = Css.Black;

    [Description("Light of the picture that takes no ink and light that takes all of it")]
    public LevelRange Tone { get; init; } = new(1f, 0f);

    [Description("Power of the eye that spaces the tones between")]
    [Range(0f, float.MaxValue, MinimumIsExclusive = true), Usual(1d, 2.4d)] public float ToneGamma { get; init; } = 2.2f;

    [Description("What counts of red, green and blue in that light. Without it the luminance does")]
    public Option<Vector3> Weights { get; init; }

    [Description("Spacings over which an edge of a mark fades")]
    [Range(0f, float.MaxValue), Usual(0d, 0.5d)] public float Softness { get; init; }

    [Description("Width on paper of a line along the edge of the marked surface, zero for none")]
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Outline { get; init; } = UnitsNet.Length.Zero;

    [Description("Ink of that line in place of that of the print")]
    public Option<Unicolour> OutlineInk { get; init; }

    [Description("Distance from the eye at which marks have faded")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public Option<UnitsNet.Length> Reach { get; init; }

    public int Seed { get; init; }

    // --- [DRAWING]

    public EffectNeeds Needs => new() { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Surface.Map(surface => Some<EffectResult>(new EffectResult.Layer(context.Encoded(surface.Drawn(this, context.Decoded(input))))));
}
