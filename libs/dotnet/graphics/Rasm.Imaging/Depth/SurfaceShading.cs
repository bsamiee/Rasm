using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SHADE]

public sealed record AmbientOcclusion([property: Range(0f, 4f)] float Strength = 1.2f) : IEffect<AmbientOcclusion> {
    public static AmbientOcclusion Default { get; } = new();

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Radius { get; init; } = UnitsNet.Length.FromMeters(1.5m);

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Thickness { get; init; } = UnitsNet.Length.FromMeters(0.35m);

    [Range(1, ShadingTypes.shading_occlusion_most_slices)][Usual(1d, 8d)] public int Slices { get; init; } = 3;

    [Range(1, ShadingTypes.shading_occlusion_most_steps)][Usual(4d, 32d)] public int Steps { get; init; } = 8;

    public int Seed { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Smoothing { get; init; } = UnitsNet.Length.FromMeters(0.35m);

    [Range(0f, 64f)] public float NormalPower { get; init; } = 8f;

    public ShortSideLength FilterStride { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(2d));

    bool IEffect<AmbientOcclusion>.Idle => Strength is 0f;

    public EffectNeeds Needs => new EffectNeeds { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] } + Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from fits in Fault.Unless(Thickness <= Radius, ImagingReason.Range, (Thickness, Radius))
           from surface in context.Sampled(Clock)
           select Some<EffectResult>(surface.Drawn(this, input));
}

public sealed record SunShadow([property: Range(0f, 1f)] float Strength = 0.65f) : IEffect<SunShadow> {
    public static SunShadow Default { get; } = new();

    public Option<Vector3> Direction { get; init; }
    public Vector3 Up { get; init; } = Vector3.UnitZ;

    [Range(0d, double.Pi / 2d)] public Angle Radius { get; init; } = Angle.FromDegrees(0.2666m);

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromMeters(12m);

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Thickness { get; init; } = UnitsNet.Length.FromMeters(0.45m);

    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Bias { get; init; } = UnitsNet.Length.FromMeters(0.02m);

    [Range(0f, 64f)][Usual(0d, 2d)] public float Clearance { get; init; }

    [Range(0f, 1f)] public (float Near, float Far) Softness { get; init; } = (0.2f, 0.35f);

    [Range(0f, 1f)] public float Fade { get; init; } = 0.25f;

    [Range(0f, 1f)] public float Grazing { get; init; } = 0.15f;

    [Range(1, ShadingTypes.shading_shadow_most_steps)][Usual(8d, 64d)] public int Steps { get; init; } = 24;

    [Range(0.125f, 8f)][Usual(1d, 3d)] public float Growth { get; init; } = 1f;

    [Range(1, 48)][Usual(1d, 16d)] public int Samples { get; init; } = 3;

    public int Seed { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    bool IEffect<SunShadow>.Idle => Strength is 0f;

    public EffectNeeds Needs => new EffectNeeds { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] } + Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => (Direction || context.Sun).Traverse(direction =>
            from valid in Fault.Unless(direction.LengthSquared() is > 0f and < float.PositiveInfinity
                && float.IsFinite(Up.LengthSquared()) && Thickness <= Reach && Bias < Thickness, ImagingReason.Range, (direction, Up, Bias, Thickness, Reach))
            from surface in context.Sampled(Clock)
            select (EffectResult)surface.Drawn(this with { Direction = direction }, input)).As();
}

// --- [LAMPS]

public sealed record RelightLamp(LampPlace Place) {
    public Unicolour Color { get; init; } = Css.White;

    [Range(0f, float.MaxValue)][Usual(0d, 4d)] public float Intensity { get; init; } = 1f;

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Range { get; init; } = UnitsNet.Length.FromMeters(10);

    [Range(0d, double.Pi / 2d)] public Angle AngularRadius { get; init; } = Angle.FromDegrees(3);

    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Radius { get; init; } = UnitsNet.Length.FromCentimeters(5);

    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length ShadowDistance { get; init; } = UnitsNet.Length.Zero;

    [Range(0f, 1f)] public float Rim { get; init; }

    internal Fin<Option<RelightLamp>> In(EffectContext context) => Place.In(context).Map(place => place.Map(standing => this with { Place = standing }));
}

public sealed record DepthRelight : IEffect<DepthRelight> {
    public static DepthRelight Default { get; } = new();

    public Seq<RelightLamp> Lamps { get; init; } = [new(new LampPlace.Headlight()) { Intensity = 1.8f, ShadowDistance = UnitsNet.Length.FromMeters(3) }];

    [Range(0f, 1f)] public float Bounce { get; init; } = 1f;

    public AmbientOcclusion Search { get; init; } = AmbientOcclusion.Default with { Strength = 1f };

    [Range(0f, 1f)] public float Roughness { get; init; } = 0.5f;

    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public float PriorIllumination { get; init; } = 1f;

    public Unicolour PriorColor { get; init; } = Css.White;

    [Range(0f, 1f)] public float Retained { get; init; } = 1f;

    [Range(0f, 2f)][Usual(0.1d, 0.6d)] public float Compared { get; init; } = 0.4f;

    [Range(0.001f, 1f)][Usual(0.03d, 0.12d)] public float Likeness { get; init; } = 0.08f;

    [Range(1, 256)][Usual(32d, 128d)] public int Comparisons { get; init; } = 96;

    [Range(0f, 1f)] public float Ambient { get; init; } = 1f;

    public Unicolour AmbientColor { get; init; } = Css.White;
    public Vector3 Sky { get; init; }

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Discontinuity { get; init; } = UnitsNet.Length.FromMeters(1);

    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length ShadowBias { get; init; } = UnitsNet.Length.FromMillimeters(5);

    [Range(1, 64)][Usual(1d, 16d)] public int ShadowRays { get; init; } = 8;

    public EffectNeeds Needs
        => Lamps.Fold(new EffectNeeds { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal, PlaneRole.Albedo] }, static (needs, lamp) => needs + lamp.Place.Needs)
            + Search.Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Over(input, context).Map(static lit => Some<EffectResult>(lit));

    internal Fin<Picture> Over(Picture input, EffectContext context)
        => from surface in context.Sampled(Search.Clock)
           from lamps in Lamps.Traverse(lamp => lamp.In(context)).As()
           select surface.Drawn(this with { Lamps = lamps.Somes().Strict() }, input);

    internal Picture Lit(Picture input, ViewSurface surface) {
        bool evens = Retained < 1f;
        DepthRelight told = this with { Comparisons = 0 };
        DepthRelight compared = Default with { Lamps = [], Compared = Compared, Likeness = Likeness, Comparisons = Comparisons, Discontinuity = Discontinuity };
        ViewSurface seen = surface with {
            Points = surface.Distances,
            Located = false,
            Light = surface.Light || (evens ? Some(surface.Read(new SurfaceReading.Shade(input, compared))) : None),
        };
        Picture color = surface.Albedo.IfNone(() => new Picture.Transformed(
            new Picture.Transformed(input, new ColorTransform.Affine(Matrix4x4.CreateScale(Vector3.One / Level(surface.Working)))), new ColorTransform.Range(Some((0f, 0f)), Some((1f, 1f)))));
        Option<Picture> sent = Lamps.IsEmpty ? None
            : seen.Gathered(told with { Ambient = 0f, Retained = 0f }, input, color).Weighed(surface.Read(new SurfaceReading.Distance()), start: 0f, red: 0f, green: 1f);
        ViewSurface around = seen with {
            Hidden = evens && Search.Strength > 0f ? seen.Hidden || Some(surface.Drawn(Search)) : None,
            Open = evens && Sky != Vector3.Zero ? seen.Open || Some(surface.Read(new SurfaceReading.Openness(Search))) : None,
            Bounced = Bounce > 0f ? seen.Bounced || sent.Map(light => surface.Read(new SurfaceReading.Bounce(light, Search))) : None,
            Frame = 0u,
        };
        Picture kept = evens || around.Bounced.IsSome ? around.Field(told with { Lamps = [] }, input) : input;
        return sent.Fold(kept, static (below, light) => below.Plus(light));
    }

    public Vector3 Level(Gamut working) => PriorIllumination * Vector3.Max(working.Linear(PriorColor).AsVector3(), new Vector3(1e-4f));
}

// --- [FORM]

public sealed record SurfaceReflection(
    [property: Range(0f, 1f)][property: Usual(0.02d, 0.1d)] float Reflectance = 0.04f)
    : IEffect<SurfaceReflection> {
    public static SurfaceReflection Default { get; } = new();

    public Option<ScenePlane> Mirror { get; init; }

    [Range(0.00001d, double.PositiveInfinity)] public UnitsNet.Length Tolerance { get; init; } = UnitsNet.Length.FromCentimeters(1d);

    [Range(0d, double.Pi / 2d)][Usual(0d, double.Pi / 6d)] public Angle Turned { get; init; } = Angle.FromDegrees(15d);

    [Range(0f, 1f)] public float Roughness { get; init; } = 0.1f;

    public Option<Unicolour> Surroundings { get; init; }

    [Range(0.00001d, double.PositiveInfinity)][Usual(0.1d, 100d)] public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromMeters(20d);

    [Range(0.000001d, double.PositiveInfinity)][Usual(0.01d, 1d)] public UnitsNet.Length Thickness { get; init; } = UnitsNet.Length.FromMeters(0.2d);

    [Range(0d, double.PositiveInfinity)][Usual(0d, 0.05d)] public UnitsNet.Length Bias { get; init; } = UnitsNet.Length.FromMeters(0.005d);

    [Range(0f, 0.5f)] public float EdgeFade { get; init; } = 0.1f;

    [Range(0f, 1f)] public float DistanceFade { get; init; } = 0.7f;

    [Range(8, 128)] public int Steps { get; init; } = 64;

    bool IEffect<SurfaceReflection>.Idle => Reflectance is 0f;

    public EffectNeeds Needs => new() { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Surface.Map(surface => Some<EffectResult>(new EffectResult.Layer(context.Encoded(surface.Drawn(this, context.Decoded(input)))) { AddsLight = true }));
}

public sealed record SurfaceRelief(
    [property: Range(0f, float.MaxValue)][property: Usual(0d, 2d)] float Ridge = 0.4f,
    [property: Range(0f, float.MaxValue)][property: Usual(0d, 2d)] float Valley = 0.7f,
    [property: Range(0f, float.MaxValue)][property: Usual(0d, 4d)] float Depth = 1f)
    : IEffect<SurfaceRelief> {
    public static SurfaceRelief Default { get; } = new();

    public static Seq<EffectLook<SurfaceRelief>> Looks { get; } = [
        new("Form", Default), new("Scan", new SurfaceRelief(0f, 0f, 2.5f) { Broad = 0.6f }), new("Machined", new SurfaceRelief(1.2f, 1.2f, 0f) { Broad = 0f }),
    ];

    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromMeters(0.5d);

    public ShortSideLength Near { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1d));
    public ShortSideLength Far { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(8d));

    [Range(0f, 1f)] public float Broad { get; init; } = 0.35f;

    bool IEffect<SurfaceRelief>.Idle => this is { Ridge: 0f, Valley: 0f, Depth: 0f };

    public EffectNeeds Needs => new() { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => context.Surface.Map(surface => Some<EffectResult>(surface.Drawn(this, input)));
}

// --- [TONES]

public enum SurfaceTone {
    Right,
    Up,
    Light,
    Facing,
    Depth,
    Measure,
}

public sealed record SurfaceTones(
    [property: Range(0f, 1f)] float Kept = 0f) : IEffect<SurfaceTones>, IDomains<SurfaceTones> {
    public static SurfaceTones Default { get; } = new();

    public static Seq<EffectLook<SurfaceTones>> Looks { get; } = [
        new("Clay", Default),
        new("Warm and Cool", new SurfaceTones(0.4f) {
            Colors = Ramps.Between(new Unicolour(ColourSpace.Rgb, 0.24d, 0.32d, 0.55d), new Unicolour(ColourSpace.Rgb, 0.98d, 0.83d, 0.58d)), Highlight = 0.3f,
        }),
        new("Depth", new SurfaceTones { Tone = SurfaceTone.Depth, Values = new LevelRange(0f, 50f), Colors = Ramps.Grayscale }),
    ];

    public static Seq<DomainRule<SurfaceTones>> Domains { get; } = [DomainRule.Of(static (SurfaceTones state) => state.Sphere, static _ => EffectFiles.Picture)];

    public SurfaceTone Tone { get; init; } = SurfaceTone.Light;
    public LevelRange Values { get; init; } = new(-1f, 1f);
    public ColorRamp Colors { get; init; } = Ramps.Between(new Unicolour(ColourSpace.Rgb, 0.27d, 0.23d, 0.21d), new Unicolour(ColourSpace.Rgb, 0.93d, 0.87d, 0.8d));
    public Option<string> Sphere { get; init; }
    public SurfaceTone RowTone { get; init; } = SurfaceTone.Up;
    public LevelRange RowValues { get; init; } = new(1f, -1f);
    public Angle Turn { get; init; } = Angle.Zero;
    public Seq<Unicolour> Materials { get; init; }
    public Option<Vector3> Light { get; init; }

    [Range(0f, float.MaxValue)][Usual(0d, 1d)] public float Highlight { get; init; }

    [Range(1f, float.MaxValue)][Usual(8d, 128d)] public float Shininess { get; init; } = 32f;

    public EffectNeeds Needs => new() { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal], Images = Sphere.ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from surface in context.Surface
           from sphere in Sphere.Traverse(context.Image).As()
           let lit = this with { Light = Light || context.Sun }
           let tones = sphere.IsSome ? lit with { Tone = SurfaceTone.Right, Values = new LevelRange(-1f, 1f) } : lit
           select Some<EffectResult>(new EffectResult.Layer(context.Encoded(
               surface.Drawn(tones, context.Decoded(input), sphere.Map(frame => Picture.Of(frame, ColorEncoding.Linear(context.Working)))))));
}

public sealed record TriplanarTexture(
    Picture Picture,
    UnitsNet.Length Width,
    UnitsNet.Length Height) {
    public TriplanarTexture(Picture picture, UnitsNet.Length tile) : this(picture, tile, tile) { }

    public ScenePlane Plane { get; init; } = ScenePlane.Level;
    public Angle Turn { get; init; } = Angle.Zero;
    public Option<float> Relief { get; init; }
    public bool Signed { get; init; }
    public float Sharpness { get; init; } = 4f;
    public float Shifting { get; init; }
    public float Turning { get; init; }
    public float Blend { get; init; } = 4f;
    public Option<uint> Material { get; init; }
    public int Seed { get; init; }
}
