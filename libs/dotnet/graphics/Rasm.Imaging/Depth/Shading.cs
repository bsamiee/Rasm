using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A picture made of the surfaces a camera sees")]
public closed record Shading(ViewSurface View) : ProceduralField {
    [Description("The scene with the light surfaces hide from each other taken away. Without a scene, the share hidden in red and its coverage in green")]
    public sealed record Occlusion(ViewSurface View, AmbientOcclusion Settings, uint Period) : Shading(View) {
        public Option<Picture> Scene { get; init; }
    }

    [Description("Mean direction light still arrives from, with its coverage in alpha")]
    public sealed record Openness(ViewSurface View, AmbientOcclusion Settings, uint Period) : Shading(View);

    [Description("Light that arrives from other surfaces in view, for the color of each surface to multiply")]
    public sealed record Bounce(ViewSurface View, [property: Description("Linear light the surfaces send")] Picture Light, AmbientOcclusion Settings, uint Period) : Shading(View);

    [Description("The scene in the shadow of the sun. Without a scene, the share of light taken away in red and its coverage in green")]
    public sealed record Shadow(ViewSurface View, Vector3 Sun, SunShadow Settings, uint Period) : Shading(View) {
        public Option<Picture> Scene { get; init; }
    }

    [Description("Linear light a mirror adds to the scene")]
    public sealed record Reflection(ViewSurface View, Picture Scene, SurfaceReflection Settings, Vector4 Surroundings) : Shading(View);

    [Description("The scene with its ridges lightened, its creases darkened and what lies behind an edge set back")]
    public sealed record Relief(
        ViewSurface View, Picture Scene, SurfaceRelief Settings,
        [property: Description("Pixels to the neighbors that draw fine edges and to those that part large shapes")] (float Near, float Far) Radii) : Shading(View);

    [Description("The surface in the colors of a table in place of its light, clear beside it")]
    public sealed record Toned(ViewSurface View, ToneAxis Across) : Shading(View) {
        [Description("What picks a row of the table, from the top")]
        public ToneAxis Down { get; init; } = new(SurfaceTone.Up, new LevelRange(1f, -1f));

        [Description("Colors the axes pick from. Without them the first axis runs from black to white")]
        public Option<Picture> Table { get; init; }

        [Description("Colors by the number of a material, which the identities of the surface state")]
        public Seq<Vector4> Materials { get; init; }

        [Description("Color that multiplies that of the material, as the corners of a scanned mesh carry")]
        public Option<Picture> Tint { get; init; }

        [Description("Color of the object, laid over that of its material")]
        public Option<Picture> Color { get; init; }

        [Description("Share the color of the object keeps")]
        [Range(0f, 1f)] public float Kept { get; init; }

        [Description("Numbers an axis reads in red")]
        public Option<Picture> Measure { get; init; }

        [Description("Direction toward the light")]
        public Vector3 Light { get; init; } = Vector3.UnitZ;

        [Description("Turn of the right and the top of the picture before the table is read")]
        public Angle Turn { get; init; } = Angle.Zero;

        [Range(0f, float.MaxValue)] public float Highlight { get; init; }
        [Range(1f, float.MaxValue)] public float Shininess { get; init; } = 32f;
    }

    public sealed record Measured(ViewSurface View, SurfaceReading Reading) : Shading(View);

    [Description("Unit directions of the surface, fitted to the points around each pixel where it states none, as for a scan")]
    public sealed record Fitted(
        ViewSurface View,
        [property: Description("Distance the fit spans, with the gaps and the noise of a scan. It rounds a corner by as much")] UnitsNet.Length Reach,
        [property: Range(1, 256)] int Samples = 32) : Shading(View);

    [Description("Whether the picture holds numbers in place of colors")]
    internal bool Counts => this is Openness or Measured or Fitted or Occlusion { Scene.IsNone: true } or Shadow { Scene.IsNone: true };
}

[Description("Darkens places where visible surfaces meet")]
public sealed record AmbientOcclusion([property: Range(0f, 4f)] float Strength = 1.2f) : IEffect<AmbientOcclusion> {
    public static AmbientOcclusion Default { get; } = new();

    [Description("Farthest surface that can cast occlusion")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Radius { get; init; } = UnitsNet.Length.FromMeters(1.5m);

    [Description("Thickness assigned to a surface along the view ray")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public UnitsNet.Length Thickness { get; init; } = UnitsNet.Length.FromMeters(0.35m);

    [Range(1, (int)ShadingTypes.metal_occlusion_most_slices), Usual(1d, 8d)] public int Slices { get; init; } = 3;
    [Range(1, (int)ShadingTypes.metal_occlusion_most_steps), Usual(4d, 32d)] public int Steps { get; init; } = 8;
    public int Seed { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    [Description("World-space spread of the filter")]
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Smoothing { get; init; } = UnitsNet.Length.FromMeters(0.35m);

    [Range(0f, 64f)] public float NormalPower { get; init; } = 8f;
    [Range(1, 8)] public int FilterStride { get; init; } = 2;

    bool IEffect<AmbientOcclusion>.Idle => Strength is 0f;

    public EffectNeeds Needs => new EffectNeeds { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] } + Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from fits in Fault.Unless(Thickness <= Radius, ImagingReason.Range, (Thickness, Radius))
           from surface in context.Surface
           select Some(context.Replacement(new Shading.Occlusion(surface, this, Clock.At(context).Period) { Scene = input }));
}

[Description("Adds sun shadows from surfaces visible in the render")]
public sealed record SunShadow([property: Range(0f, 1f)] float Strength = 0.65f) : IEffect<SunShadow> {
    public static SunShadow Default { get; } = new();

    [Description("Uses the scene sun when no direction is set")]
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
    [Range(0f, 64f), Usual(0d, 2d)] public float Clearance { get; init; }

    [Description("Shares of the thickness over which a shadow grows in and dies out")]
    [Range(0f, 1f)] public (float Near, float Far) Softness { get; init; } = (0.2f, 0.35f);

    [Description("Share of the reach over which shade fades out")]
    [Range(0f, 1f)] public float Fade { get; init; } = 0.25f;

    [Description("Cosine to the sun below which shade fades on its own surface")]
    [Range(0f, 1f)] public float Grazing { get; init; } = 0.15f;

    [Range(1, (int)ShadingTypes.metal_shadow_most_steps), Usual(8d, 64d)] public int Steps { get; init; } = 24;

    [Description("Power by which steps grow with the distance. 1 keeps them even")]
    [Range(0.125f, 8f), Usual(1d, 3d)] public float Growth { get; init; } = 1f;
    [Range(1, 48), Usual(1d, 16d)] public int Samples { get; init; } = 3;
    public int Seed { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    bool IEffect<SunShadow>.Idle => Strength is 0f;

    public EffectNeeds Needs => new EffectNeeds { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] } + Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => (Direction || context.Lights.Bind(static lights => lights.Sun.Map(static sun => sun.AsVector3())))
            .Traverse(direction => Cast(input, context, direction)).As();

    private Fin<EffectResult> Cast(Picture input, EffectContext context, Vector3 direction)
        => from valid in Fault.Unless(direction.LengthSquared() is > 0f and < float.PositiveInfinity
               && float.IsFinite(Up.LengthSquared()) && Thickness <= Reach && Bias < Thickness, ImagingReason.Range, (direction, Up, Bias, Thickness, Reach))
           from surface in context.Surface
           select context.Replacement(new Shading.Shadow(surface, direction, this, Clock.At(context).Period) { Scene = input });
}

[Description("Mirrors what the picture shows in a polished floor, still water or every surface")]
public sealed record SurfaceReflection(
    [property: Description("Share of light mirrored straight on. It rises to all of it at a glancing angle")][property: Range(0f, 1f), Usual(0.02d, 0.1d)] float Reflectance = 0.04f)
    : IEffect<SurfaceReflection> {
    public static SurfaceReflection Default { get; } = new();

    [Description("Plane that mirrors. Without one every surface does")]
    public Option<MirrorPlane> Mirror { get; init; }

    [Description("0 for a clear mirror, more for a brushed or a dull one")]
    [Range(0f, 1f)] public float Roughness { get; init; } = 0.1f;

    [Description("Color where a mirrored ray meets nothing in the picture. Without one nothing is added there")]
    public Option<Unicolour> Surroundings { get; init; }

    [Description("Farthest thing mirrored")]
    [Range(0.00001d, double.PositiveInfinity), Usual(0.1d, 100d)] public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromMeters(20d);

    [Description("Thickness of a sampled surface along the view ray")]
    [Range(0.000001d, double.PositiveInfinity), Usual(0.01d, 1d)] public UnitsNet.Length Thickness { get; init; } = UnitsNet.Length.FromMeters(0.2d);

    [Description("Moves the start of a mirrored ray off the surface")]
    [Range(0d, double.PositiveInfinity), Usual(0d, 0.05d)] public UnitsNet.Length Bias { get; init; } = UnitsNet.Length.FromMeters(0.005d);

    [Description("Share of the picture over which reflections fade at its edges")]
    [Range(0f, 0.5f)] public float EdgeFade { get; init; } = 0.1f;

    [Description("Share of the reach from which reflections fade, 1 for never")]
    [Range(0f, 1f)] public float DistanceFade { get; init; } = 0.7f;

    [Range(8, 128)] public int Steps { get; init; } = 64;

    bool IEffect<SurfaceReflection>.Idle => Reflectance is 0f;

    public EffectNeeds Needs => new() { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Surface.Map(surface => Some<EffectResult>(new EffectResult.Layer(context.Encoded(context.Field(
            new Shading.Reflection(surface, context.Decoded(input), this, Surroundings.Map(context.Working.Linear).IfNone(Vector4.Zero))))) { AddsLight = true }));
}

[Description("Lightens edges that stand out, darkens creases and sets back what lies behind, so a plain view reads as form")]
public sealed record SurfaceRelief(
    [property: Description("Light an edge that stands out gains")][property: Range(0f, float.MaxValue), Usual(0d, 2d)] float Ridge = 0.4f,
    [property: Description("Light a crease loses")][property: Range(0f, float.MaxValue), Usual(0d, 2d)] float Valley = 0.7f,
    [property: Description("Stops lost at a surface twice as far as the neighbor it lies behind")][property: Range(0f, float.MaxValue), Usual(0d, 4d)] float Depth = 1f)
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

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Surface.Map(surface => Some(context.Replacement(
            new Shading.Relief(surface, input, this, ((float)Near.Pixels(context.Canvas), (float)Far.Pixels(context.Canvas))))));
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
        new("Depth", new SurfaceTones { Tone = new(SurfaceTone.Depth, new LevelRange(0f, 50f)), Colors = Ramps.Grayscale }),
    ];

    public static Seq<DomainRule<SurfaceTones>> Domains { get; } = [DomainRule.Of(static (SurfaceTones state) => state.Sphere, static _ => EffectFiles.Picture)];

    public ToneAxis Tone { get; init; } = new(SurfaceTone.Light, new LevelRange(-1f, 1f));
    public ColorRamp Colors { get; init; } = Ramps.Between(new Unicolour(ColourSpace.Rgb, 0.27d, 0.23d, 0.21d), new Unicolour(ColourSpace.Rgb, 0.93d, 0.87d, 0.8d));

    [Description("Picture of a painted or photographed sphere, whose colors each surface takes by the way it faces")]
    public Option<string> Sphere { get; init; }

    [Description("Uses the scene sun when no direction is set, and a lamp over the camera without one")]
    public Option<Vector3> Light { get; init; }

    [Range(0f, float.MaxValue), Usual(0d, 1d)] public float Highlight { get; init; }
    [Range(1f, float.MaxValue), Usual(8d, 128d)] public float Shininess { get; init; } = 32f;

    public EffectNeeds Needs => new() { Guides = [PlaneRole.Depth], OptionalGuides = [PlaneRole.Normal], Images = Sphere.ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from surface in context.Surface
           from ramp in context.Ramp(Colors)
           from colors in PixelFrame.Row(ramp.Samples.AsSpan(), new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Linear(context.Working)))
           from sphere in Sphere.Traverse(context.Image).As()
           let light = Light || context.Lights.Bind(static lights => lights.Sun.Map(static sun => sun.AsVector3()))
           select Some(context.Layer(new Shading.Toned(surface, sphere.IsSome ? new(SurfaceTone.Right, new LevelRange(-1f, 1f)) : Tone) {
               Table = Picture.Of(sphere.IfNone(colors), ColorEncoding.Linear(context.Working)), Color = context.Decoded(input), Kept = Kept, Highlight = Highlight, Shininess = Shininess,
               Light = light.Filter(static way => way.LengthSquared() > 0f).IfNone(() => Vector3.TransformNormal(new(-0.4f, 0.6f, 0.7f), surface.Camera.ViewToWorld)),
           }, context.Encoded));
}
