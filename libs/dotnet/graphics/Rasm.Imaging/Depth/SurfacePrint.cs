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

public sealed record SurfaceMark(HatchFamily Family) {
    public Option<Unicolour> Ink { get; init; }

    public Option<uint> Material { get; init; }

    public Option<uint> Cut { get; init; }

    public SurfaceFacing Facing { get; init; }

    public Option<ScenePlane> Plane { get; init; }

    internal Seq<SurfaceMark> Crossed(float onset, float full)
        => [this, this with { Family = Family with { Angle = Family.Angle + Angle.FromDegrees(90d), Marks = Family.Marks with { Onset = onset, Full = full } } }];
}

public closed record MarkSheet {
    public sealed record Model(ScenePlane Plane) : MarkSheet {
        [Range(0f, float.MaxValue)][Usual(0d, 16d)] public float Sharpness { get; init; } = 4f;

        public Seq<ScenePlane> Cuts { get; init; }
    }

    public sealed record Surface : MarkSheet {
        public Option<Vector3> Axis { get; init; }

        [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Neighborhood { get; init; } = UnitsNet.Length.Zero;
    }

    public sealed record Flat(ScenePlane Plane) : MarkSheet {
        public bool Grounded { get; init; }
    }

    public sealed record Screen : MarkSheet;
}

public sealed record SurfacePrint(
    Seq<SurfaceMark> Marks) : IEffect<SurfacePrint>, IDomains<SurfacePrint> {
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

    [Range(0d, double.PositiveInfinity)][Usual(0.002d, 0.03d)] public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)][Usual(0.001d, 0.5d)] public Option<UnitsNet.Length> Pitch { get; init; }

    [Range(0, 100)] public Option<int> Steps { get; init; }

    [Range(2, 1024)][Usual(2d, 10d)] public int Growth { get; init; } = 2;

    [Range(0f, 1f)][Usual(0.1d, 0.5d)] public float Aspect { get; init; } = 0.2f;

    // --- [INK]

    public Angle Angle { get; init; } = Angle.FromDegrees(45d);
    public MarkSheet Sheet { get; init; } = new MarkSheet.Model(ScenePlane.Level);
    public Unicolour Paper { get; init; } = Css.White;
    public Unicolour Ink { get; init; } = Css.Black;

    public LevelRange Tone { get; init; } = new(1f, 0f);

    [Range(0f, float.MaxValue, MinimumIsExclusive = true)][Usual(1d, 2.4d)] public float ToneGamma { get; init; } = 2.2f;

    public Option<Vector3> Weights { get; init; }

    [Range(0f, float.MaxValue)][Usual(0d, 0.5d)] public float Softness { get; init; }

    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Outline { get; init; } = UnitsNet.Length.Zero;

    public Option<Unicolour> OutlineInk { get; init; }

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public Option<UnitsNet.Length> Reach { get; init; }

    public int Seed { get; init; }

    // --- [DRAWING]

    public EffectNeeds Needs => new() { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Surface.Map(surface => Some<EffectResult>(new EffectResult.Layer(context.Encoded(surface.Drawn(this, context.Decoded(input))))));
}
