using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SurfaceFacing {
    Any,
    Up,
    Down,
    Side,
}

[Description("Parallel lines, dashes, dots or strokes in one ink, with lengths in spacings of the print and a pen in points of the page")]
public sealed record SurfaceMark([property: Description("Its angle turns from the direction of the print")] HatchFamily Family) {
    [Description("Ink of these marks in place of that of the print")]
    public Option<Unicolour> Ink { get; init; }

    [Description("Number of the material marked, which the identities of the surface state. Without one every material is")]
    public Option<uint> Material { get; init; }

    [Description("Cutting plane whose faces are marked, counted from one, with zero for surfaces no plane opened. Without one all are")]
    public Option<uint> Cut { get; init; }

    [Description("Face of the shared frame that takes this ink")]
    public SurfaceFacing Facing { get; init; }

    [Description("Plane of this mark in place of the shared projection")]
    public Option<ScenePlane> Plane { get; init; }

    internal Seq<SurfaceMark> Crossed(float onset, float full)
        => [this, this with { Family = Family with { Angle = Family.Angle + Angle.FromDegrees(90d), Marks = Family.Marks with { Onset = onset, Full = full } } }];
}

[Description("What marks lie on")]
public closed record MarkSheet {
    [Description("The surfaces of a model, each under the plane of the sheet it faces most, as the floors and walls of a building")]
    public sealed record Model(ScenePlane Plane) : MarkSheet {
        [Description("Power by which one plane gives way to the next on a turning surface, zero to change at once")]
        [Range(0f, float.MaxValue)] [Usual(0d, 16d)] public float Sharpness { get; init; } = 4f;

        [Description("Plane of each cut, in the order the identities of the surface count them. The faces it opened are marked on it")]
        public Seq<ScenePlane> Cuts { get; init; }
    }

    [Description("Rows along the strongest curvature or the tangent of an axis, turned by each mark's angle")]
    public sealed record Surface : MarkSheet {
        public Option<Vector3> Axis { get; init; }

        [Description("Radius over which to measure the bend, one pixel when zero")]
        [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Neighborhood { get; init; } = UnitsNet.Length.Zero;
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

    public static SurfacePrint Default { get; } = new(new SurfaceMark(HatchFamily.Lines with { Wander = 0.1f, Marks = StrokeMarks.Ruled with { Width = 0.68f } }).Crossed(onset: 0.52f, full: 0.74f));
    public static SurfacePrint Dots { get; } = new([new SurfaceMark(HatchFamily.Dots with { Marks = StrokeMarks.Ruled with { Width = 0.96f } })]);
    public static SurfacePrint Strokes { get; } = new(new SurfaceMark(HatchFamily.Strokes).Crossed(onset: 0.5f, full: 0.8f));
    public static SurfacePrint Pencil { get; } = new(new SurfaceMark(HatchFamily.Pencil).Crossed(onset: 0.5f, full: 0.8f));

    public static Seq<EffectLook<SurfacePrint>> Looks { get; } = [
        new("Hatch", Default), new(nameof(Dots), Dots), new(nameof(Strokes), Strokes), new(nameof(Pencil), Pencil),
    ];

    public static Seq<DomainRule<SurfacePrint>> Domains { get; } = [
        DomainRule.Of(static (SurfacePrint state) => state.Angle, static _ => Scale.Angle with { Curve = new ScaleCurve.Periodic(double.Tau) }),
    ];

    // --- [SPACING]

    [Description("Least spacing in the picture")]
    [Range(0d, double.PositiveInfinity)] [Usual(0.002d, 0.03d)] public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));

    [Description("Spacing on the model itself, which marks keep as the view comes closer. Without one they stay as far apart in the picture from every distance")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] [Usual(0.001d, 0.5d)] public Option<UnitsNet.Length> Pitch { get; init; }

    [Description("Times that spacing may grow as the view moves away, none for as many as keep marks apart in the picture")]
    [Range(0, 100)] public Option<int> Steps { get; init; }

    [Description("Whole number it grows by each time, so that lines stay where they are")]
    [Range(2, 1024)] [Usual(2d, 10d)] public int Growth { get; init; } = 2;

    [Description("Least share of the wider step across a pixel the narrower one counts for, so marks stay apart at a glancing angle")]
    [Range(0f, 1f)] [Usual(0.1d, 0.5d)] public float Aspect { get; init; } = 0.2f;

    // --- [INK]

    public Angle Angle { get; init; } = Angle.FromDegrees(45d);
    public MarkSheet Sheet { get; init; } = new MarkSheet.Model(ScenePlane.Level);
    public Unicolour Paper { get; init; } = Css.White;
    public Unicolour Ink { get; init; } = Css.Black;

    [Description("Light of the picture that takes no ink and light that takes all of it")]
    public LevelRange Tone { get; init; } = new(1f, 0f);

    [Description("Power of the eye that spaces the tones between")]
    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] [Usual(1d, 2.4d)] public float ToneGamma { get; init; } = 2.2f;

    [Description("What counts of red, green and blue in that light. Without it the luminance does")]
    public Option<Vector3> Weights { get; init; }

    [Description("Spacings over which an edge of a mark fades")]
    [Range(0f, float.MaxValue)] [Usual(0d, 0.5d)] public float Softness { get; init; }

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
