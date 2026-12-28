using System.ComponentModel;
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

[Description("Darkens places where visible surfaces meet")]
public sealed record AmbientOcclusion([property: Range(0f, 4f)] float Strength = 1.2f) : IEffect<AmbientOcclusion> {
    public static AmbientOcclusion Default { get; } = new();

    [Description("Farthest surface that can cast occlusion")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Radius { get; init; } = UnitsNet.Length.FromMeters(1.5m);

    [Description("Thickness assigned to a surface along the view ray")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Thickness { get; init; } = UnitsNet.Length.FromMeters(0.35m);

    [Range(1, ShadingTypes.shading_occlusion_most_slices)] [Usual(1d, 8d)] public int Slices { get; init; } = 3;
    [Range(1, ShadingTypes.shading_occlusion_most_steps)] [Usual(4d, 32d)] public int Steps { get; init; } = 8;
    public int Seed { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    [Description("World-space spread of the filter")]
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Smoothing { get; init; } = UnitsNet.Length.FromMeters(0.35m);

    [Range(0f, 64f)] public float NormalPower { get; init; } = 8f;
    [Description("Way between the samples the filter mixes, so a larger picture is smoothed alike")]
    public ShortSideLength FilterStride { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(2d));

    bool IEffect<AmbientOcclusion>.Idle => Strength is 0f;

    public EffectNeeds Needs => new EffectNeeds { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] } + Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from fits in Fault.Unless(Thickness <= Radius, ImagingReason.Range, (Thickness, Radius))
           from surface in context.Sampled(Clock)
           select Some<EffectResult>(surface.Drawn(this, input));
}

[Description("Adds sun shadows from surfaces visible in the render")]
public sealed record SunShadow([property: Range(0f, 1f)] float Strength = 0.65f) : IEffect<SunShadow> {
    public static SunShadow Default { get; } = new();

    [Description("Direction toward the sun. Without one that of the scene casts the shadow")]
    public Option<Vector3> Direction { get; init; }

    [Description("Direction away from the ground, below which the sun is down. Zero for a light that is always up")]
    public Vector3 Up { get; init; } = Vector3.UnitZ;
    [Range(0d, double.Pi / 2d)] public Angle Radius { get; init; } = Angle.FromDegrees(0.2666m);

    [Description("Farthest visible surface that can cast shade")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromMeters(12m);

    [Description("Thickness of a sampled surface along the view ray")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Thickness { get; init; } = UnitsNet.Length.FromMeters(0.45m);

    [Description("Moves the start of a shadow ray off the surface")]
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Bias { get; init; } = UnitsNet.Length.FromMeters(0.02m);

    [Description("Pixels around a surface where nothing casts a shadow on it")]
    [Range(0f, 64f)] [Usual(0d, 2d)] public float Clearance { get; init; }

    [Description("Shares of the thickness over which a shadow grows in and dies out")]
    [Range(0f, 1f)] public (float Near, float Far) Softness { get; init; } = (0.2f, 0.35f);

    [Description("Share of the reach over which shade fades out")]
    [Range(0f, 1f)] public float Fade { get; init; } = 0.25f;

    [Description("Cosine to the sun below which shade fades on its own surface")]
    [Range(0f, 1f)] public float Grazing { get; init; } = 0.15f;

    [Range(1, ShadingTypes.shading_shadow_most_steps)] [Usual(8d, 64d)] public int Steps { get; init; } = 24;

    [Description("Power by which steps grow with the distance. 1 keeps them even")]
    [Range(0.125f, 8f)] [Usual(1d, 3d)] public float Growth { get; init; } = 1f;
    [Range(1, 48)] [Usual(1d, 16d)] public int Samples { get; init; } = 3;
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

[Description("A lamp that lights a picture again")]
public sealed record RelightLamp(LampPlace Place) {
    public Unicolour Color { get; init; } = Css.White;

    [Description("Light that falls on a surface facing the lamp, a meter from one that stands at a place. It multiplies the light of a lamp with a shape of its own")]
    [Range(0f, float.MaxValue)] [Usual(0d, 4d)] public float Intensity { get; init; } = 1f;

    [Description("Distance to which a lamp that stands at a place shines")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Range { get; init; } = UnitsNet.Length.FromMeters(10);

    [Description("Half the angle the lamp fills, from a meter where it stands at a place, which widens its shine and the edge of its shadow. A shape of its own states that")]
    [Range(0d, double.Pi / 2d)] public Angle AngularRadius { get; init; } = Angle.FromDegrees(3);

    [Description("Distance over which a shadow is searched, zero for none")]
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length ShadowDistance { get; init; } = UnitsNet.Length.Zero;

    [Description("Share of the light kept for edges that turn away")]
    [Range(0f, 1f)] public float Rim { get; init; }

    internal Fin<Option<RelightLamp>> In(EffectContext context) => Place.In(context).Map(place => place.Map(standing => this with { Place = standing }));
}

[Description("Lights a picture again from its depth, with the shadows its lamps cast and the light its surfaces send each other")]
public sealed record DepthRelight : IEffect<DepthRelight> {
    public static DepthRelight Default { get; } = new();

    public Seq<RelightLamp> Lamps { get; init; } = [new(new LampPlace.Headlight()) { Intensity = 1.8f, ShadowDistance = UnitsNet.Length.FromMeters(3) }];

    [Description("Share of the light of the lamps that surfaces pass on to each other")]
    [Range(0f, 1f)] public float Bounce { get; init; } = 1f;

    [Description("How far and how finely surfaces are searched for the light they pass on, and hide from each other once the old light is evened out")]
    public AmbientOcclusion Search { get; init; } = AmbientOcclusion.Default with { Strength = 1f };

    [Range(0f, 1f)] public float Roughness { get; init; } = 0.5f;

    [Description("What a white surface in the full light shows in the picture, by which it tells the color of its surfaces")]
    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public float PriorIllumination { get; init; } = 1f;
    public Unicolour PriorColor { get; init; } = Css.White;

    [Description("Share of the old light that stays with its shadows. 1 adds the lamps to the scene, 0 evens the old light out first")]
    [Range(0f, 1f)] public float Retained { get; init; } = 1f;

    [Description("Distance over which places of one hue are compared to even the old light out, in short sides of the picture. The brightest of them count as fully lit")]
    [Range(0f, 2f)] [Usual(0.1d, 0.6d)] public float Compared { get; init; } = 0.4f;

    [Description("Difference of hue and chroma at which two places stop counting as one substance")]
    [Range(0.001f, 1f)] [Usual(0.03d, 0.12d)] public float Likeness { get; init; } = 0.08f;

    [Description("Places compared for each pixel")]
    [Range(1, 256)] [Usual(32d, 128d)] public int Comparisons { get; init; } = 96;

    [Description("Light from every side once the old light is evened out, as a share of the full light")]
    [Range(0f, 1f)] public float Ambient { get; init; } = 1f;

    [Description("Color of that light. A dim blue turns noon into dusk")]
    public Unicolour AmbientColor { get; init; } = Css.White;

    [Description("Direction that light comes from, as up for a sky, as long as the share of it that does. Zero for as much from every side")]
    public Vector3 Sky { get; init; }

    [Description("Distance between surfaces that hide one another")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Discontinuity { get; init; } = UnitsNet.Length.FromMeters(1);

    [Description("Distance behind a surface where its shadow starts")]
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length ShadowBias { get; init; } = UnitsNet.Length.FromMillimeters(5);

    [Description("Rays spread over a lamp that has a size, which soften the edge of its shadow. 1 goes toward its middle")]
    [Range(1, 64)] [Usual(1d, 16d)] public int ShadowRays { get; init; } = 8;

    public EffectNeeds Needs
        => Lamps.Fold(new EffectNeeds { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal, PlaneRole.Albedo] }, static (needs, lamp) => needs + lamp.Place.Needs)
            + Search.Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Over(input, context).Map(static lit => Some<EffectResult>(lit));

    [Description("A picture of the surfaces in view under these lamps")]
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

    [Description("What a white surface in the full old light shows in the primaries of a picture")]
    public Vector3 Level(Gamut working) => PriorIllumination * Vector3.Max(working.Linear(PriorColor).AsVector3(), new Vector3(1e-4f));
}

// --- [FORM]

[Description("Mirrors what the picture shows in a polished floor, still water or every surface")]
public sealed record SurfaceReflection(
    [property: Description("Share of light mirrored straight on. It rises to all of it at a glancing angle")][property: Range(0f, 1f)] [property: Usual(0.02d, 0.1d)] float Reflectance = 0.04f)
    : IEffect<SurfaceReflection> {
    public static SurfaceReflection Default { get; } = new();

    [Description("Plane that mirrors, as a floor, a table or still water. Without one every surface does")]
    public Option<ScenePlane> Mirror { get; init; }

    [Description("Distance from that plane at which a surface still belongs to it")]
    [Range(0.00001d, double.PositiveInfinity)] public UnitsNet.Length Tolerance { get; init; } = UnitsNet.Length.FromCentimeters(1d);

    [Description("Farthest a surface turns from that plane and still belongs to it")]
    [Range(0d, double.Pi / 2d)] [Usual(0d, double.Pi / 6d)] public Angle Turned { get; init; } = Angle.FromDegrees(15d);

    [Description("0 for a clear mirror, more for a brushed or a dull one")]
    [Range(0f, 1f)] public float Roughness { get; init; } = 0.1f;

    [Description("Color where a mirrored ray meets nothing in the picture. Without one nothing is added there")]
    public Option<Unicolour> Surroundings { get; init; }

    [Description("Farthest thing mirrored")]
    [Range(0.00001d, double.PositiveInfinity)] [Usual(0.1d, 100d)] public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromMeters(20d);

    [Description("Thickness of a sampled surface along the view ray")]
    [Range(0.000001d, double.PositiveInfinity)] [Usual(0.01d, 1d)] public UnitsNet.Length Thickness { get; init; } = UnitsNet.Length.FromMeters(0.2d);

    [Description("Moves the start of a mirrored ray off the surface")]
    [Range(0d, double.PositiveInfinity)] [Usual(0d, 0.05d)] public UnitsNet.Length Bias { get; init; } = UnitsNet.Length.FromMeters(0.005d);

    [Description("Share of the picture over which reflections fade at its edges")]
    [Range(0f, 0.5f)] public float EdgeFade { get; init; } = 0.1f;

    [Description("Share of the reach from which reflections fade, 1 for never")]
    [Range(0f, 1f)] public float DistanceFade { get; init; } = 0.7f;

    [Range(8, 128)] public int Steps { get; init; } = 64;

    bool IEffect<SurfaceReflection>.Idle => Reflectance is 0f;

    public EffectNeeds Needs => new() { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Surface.Map(surface => Some<EffectResult>(new EffectResult.Layer(context.Encoded(surface.Drawn(this, context.Decoded(input)))) { AddsLight = true }));
}

[Description("Lightens edges that stand out, darkens creases and sets back what lies behind, so a plain view reads as form")]
public sealed record SurfaceRelief(
    [property: Description("Light an edge that stands out gains")][property: Range(0f, float.MaxValue)] [property: Usual(0d, 2d)] float Ridge = 0.4f,
    [property: Description("Light a crease loses")][property: Range(0f, float.MaxValue)] [property: Usual(0d, 2d)] float Valley = 0.7f,
    [property: Description("Stops lost at a surface twice as far as the neighbor it lies behind")][property: Range(0f, float.MaxValue)] [property: Usual(0d, 4d)] float Depth = 1f)
    : IEffect<SurfaceRelief> {
    public static SurfaceRelief Default { get; } = new();
    public static Seq<EffectLook<SurfaceRelief>> Looks { get; } = [
        new("Form", Default), new("Scan", new SurfaceRelief(0f, 0f, 2.5f) { Broad = 0.6f }), new("Machined", new SurfaceRelief(1.2f, 1.2f, 0f) { Broad = 0f }),
    ];

    [Description("Way to a neighbor beyond which it belongs to another surface and forms no ridge or crease")]
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromMeters(0.5d);

    [Description("Way to the neighbors that draw fine edges")]
    public ShortSideLength Near { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1d));

    [Description("Way to the neighbors that part large shapes")]
    public ShortSideLength Far { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(8d));

    [Description("Weight of the farther neighbors against the near ones")]
    [Range(0f, 1f)] public float Broad { get; init; } = 0.35f;

    bool IEffect<SurfaceRelief>.Idle => this is { Ridge: 0f, Valley: 0f, Depth: 0f };

    public EffectNeeds Needs => new() { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => context.Surface.Map(surface => Some<EffectResult>(surface.Drawn(this, input)));
}

// --- [TONES]

[Description("What a tone of a surface follows")]
public enum SurfaceTone {
    [Description("Cosine between the surface and the right of the picture")] Right,
    [Description("Cosine between the surface and the top of the picture")] Up,
    [Description("Cosine between the surface and the light")] Light,
    [Description("Cosine between the surface and the eye")] Facing,
    [Description("Meters from the eye along the view")] Depth,
    [Description("Number the view states at each point")] Measure,
}

[Description("Colors a surface by one of its tones in place of its light, as clay, warm and cool paper or a map of depth")]
public sealed record SurfaceTones(
    [property: Description("Share the colors of the picture keep")][property: Range(0f, 1f)] float Kept = 0f) : IEffect<SurfaceTones>, IDomains<SurfaceTones> {
    public static SurfaceTones Default { get; } = new();
    public static Seq<EffectLook<SurfaceTones>> Looks { get; } = [
        new("Clay", Default),
        new("Warm and Cool", new SurfaceTones(0.4f) {
            Colors = Ramps.Between(new Unicolour(ColourSpace.Rgb, 0.24d, 0.32d, 0.55d), new Unicolour(ColourSpace.Rgb, 0.98d, 0.83d, 0.58d)), Highlight = 0.3f,
        }),
        new("Depth", new SurfaceTones { Tone = SurfaceTone.Depth, Values = new LevelRange(0f, 50f), Colors = Ramps.Grayscale }),
    ];

    public static Seq<DomainRule<SurfaceTones>> Domains { get; } = [DomainRule.Of(static (SurfaceTones state) => state.Sphere, static _ => EffectFiles.Picture)];

    [Description("What picks a color, or a column of a table")]
    public SurfaceTone Tone { get; init; } = SurfaceTone.Light;

    [Description("Values at the first and the last color, whichever is the larger")]
    public LevelRange Values { get; init; } = new(-1f, 1f);

    public ColorRamp Colors { get; init; } = Ramps.Between(new Unicolour(ColourSpace.Rgb, 0.27d, 0.23d, 0.21d), new Unicolour(ColourSpace.Rgb, 0.93d, 0.87d, 0.8d));

    [Description("Picture of a painted or photographed sphere, whose colors each surface takes by the way it faces")]
    public Option<string> Sphere { get; init; }

    [Description("What picks a row of a table, from the top")]
    public SurfaceTone RowTone { get; init; } = SurfaceTone.Up;
    public LevelRange RowValues { get; init; } = new(1f, -1f);

    [Description("Turn of the right and the top of the picture before a table is read")]
    public Angle Turn { get; init; } = Angle.Zero;

    [Description("Colors by the number of a material, under those the picture keeps")]
    public Seq<Unicolour> Materials { get; init; }

    [Description("Direction toward the light. Without one the sun of the scene lights the surface, or a lamp over the camera")]
    public Option<Vector3> Light { get; init; }

    [Range(0f, float.MaxValue)] [Usual(0d, 1d)] public float Highlight { get; init; }
    [Range(1f, float.MaxValue)] [Usual(8d, 128d)] public float Shininess { get; init; } = 32f;

    public EffectNeeds Needs => new() { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal], Images = Sphere.ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from surface in context.Surface
           from sphere in Sphere.Traverse(context.Image).As()
           let lit = this with { Light = Light || context.Sun }
           let tones = sphere.IsSome ? lit with { Tone = SurfaceTone.Right, Values = new LevelRange(-1f, 1f) } : lit
           select Some<EffectResult>(new EffectResult.Layer(context.Encoded(
               surface.Drawn(tones, context.Decoded(input), sphere.Map(frame => Picture.Of(frame, ColorEncoding.Linear(context.Working)))))));
}

[Description("A picture laid over surfaces again and again from the planes they face. It gives a color, over the picture drawn on, or the normals of its relief")]
public sealed record TriplanarTexture(
    [property: Description("Linear color, or directions with right in red and up in green, its first row at the top")] Picture Picture,
    [property: Description("Width and height of one repeat")] UnitsNet.Length Tile) {
    [Description("Plane it starts on, upright along its up. It lies on the planes square to that one as well")]
    public ScenePlane Plane { get; init; } = ScenePlane.Level;
    public Angle Turn { get; init; } = Angle.Zero;

    [Description("Height of the relief its directions give. Without one the picture is a color")]
    public Option<float> Relief { get; init; }

    [Description("Whether those directions run from -1 to 1, in place of 0 to 1")]
    public bool Signed { get; init; }

    [Description("Power by which one plane gives way to the next on a turning surface")]
    [Range(1f, 32f)] [Usual(1d, 16d)] public float Sharpness { get; init; } = 4f;

    [Description("Share of a repeat by which copies move apart, so that no repeat shows. 0 lays the plain tile")]
    [Range(0f, 1f)] public float Shifting { get; init; }

    [Description("Share of a whole turn by which copies turn apart")]
    [Range(0f, 1f)] public float Turning { get; init; }

    [Description("Power by which one copy gives way to the next")]
    [Range(1f, 16f)] [Usual(1d, 8d)] public float Blend { get; init; } = 4f;

    [Description("Number of the material that has the texture. Without one every material has")]
    public Option<uint> Material { get; init; }
    public int Seed { get; init; }
}
