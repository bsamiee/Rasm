using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ShutterCurve([property: Description("Time from the first light to the last")] NodaTime.Duration Exposure) : IDomains<ShutterCurve> {
    public static Seq<DomainRule<ShutterCurve>> Domains { get; } = [
        DomainRule.Of(static (ShutterCurve held) => held.Exposure, static _ => new Scale(new Notation.Time(NodaTime.Duration.FromMilliseconds(1))).Above(0d)),
    ];

    [Description("Share of the exposure the blades take to open")]
    [Range(0f, 1f)] public float Opening { get; init; }

    [Description("Share of the exposure the blades take to close")]
    [Range(0f, 1f)] public float Closing { get; init; }

    [Description("Exposures from the pictured moment to the middle of the exposure, -0.5 to end on it")]
    [Range(-1f, 1f)] public float Phase { get; init; }

    public bool IsValid => Exposure >= NodaTime.Duration.Zero && Opening is >= 0f and <= 1f && Closing is >= 0f and <= 1f && float.IsFinite(Phase);

    internal float Opened(float moment) {
        Vector2 blades = new Vector2(Opening, Closing) / float.Max(Opening + Closing, 1f);
        return float.Min(1f, float.Min(moment / blades.X, (1f - moment) / blades.Y));
    }
}

public sealed record FlowSettings {
    public static FlowSettings Default { get; } = new();

    [Description("Lightness step per pixel below which a patch takes the motion around it")]
    [Range(0f, 1f, MinimumIsExclusive = true)] public float Contrast { get; init; } = 0.004f;

    [Description("Lightness error at which a pixel loses half its say")]
    [Range(0f, 1f, MinimumIsExclusive = true)] public float Outlier { get; init; } = 0.12f;

    [Description("Refinements of each vector")]
    [Range(1, 32)] public int Steps { get; init; } = 3;

    [Description("Pixels both directions may disagree by and still be trusted")]
    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public float Tolerance { get; init; } = 0.5f;

    [Description("Share of its length a vector may disagree by on top")]
    [Range(0f, 1f)] public float Relative { get; init; } = 0.02f;

    [Description("Share of the textured picture that has to agree for both to be one shot, 0 to find no cut")]
    [Range(0f, 1f)] public float Cut { get; init; } = 0.25f;

    [Description("Farthest motion between the pictures")]
    public ShortSideLength Reach { get; init; } = ShortSideLength.Create(0.12f);
}

public closed record Reprojection : ProceduralField {
    public sealed record Relight(
        Picture Picture, Picture Depth, Option<Picture> Normal, Option<Picture> Albedo, Camera Camera,
        Seq<RelightLamp> Lamps, float Discontinuity, float ShadowBias, float Roughness, float PriorIllumination) : Reprojection;

    [Description("Blur along the motion of each point to its place an interval of the shutter ago, as Velocity and Flow measure it")]
    public sealed record Blur(
        Picture Picture, Picture Motion, ShutterCurve Shutter,
        [property: Description("Time between the two moments a motion vector joins")] NodaTime.Duration Interval,
        [property: Description("Farthest a point moves from its pictured place, at most 32 tiles")] ShortSideLength Radius,
        int Taps, int Tile) : Reprojection {
        [Description("Meters to the surface of each pixel, which sorts what hides what")]
        public Option<Picture> Depth { get; init; }

        [Description("Meters between surfaces that hide one another")]
        public float Discontinuity { get; init; } = 1f;

        [Description("Seconds from the first column and row to the last, as a rolling shutter reads them")]
        public Vector2 Readout { get; init; }
    }

    [Description("Pixels from each point to its place under the previous camera, trust from 0 to 1, and the change of distance in meters")]
    public sealed record Velocity(Picture Depth, Camera Current, Camera Previous) : Reprojection;

    [Description("Pixels from each point of the picture to its place in the target, with trust from 0 to 1 in the third channel, below 0 all over past a cut")]
    public sealed record Flow(Picture Picture, Picture Target, FlowSettings Settings) : Reprojection;

    [Description("Picture between two others, its moment the share of the way to the second")]
    public sealed record Between(Picture Picture, Picture Next, FlowSettings Settings, float Moment, int Tile) : Reprojection;
}

[Description("Lamp in the world. Without a range, Place is the direction toward it")]
public readonly record struct RelightLamp(Vector3 Place, float Range, Vector3 Radiance, float AngularRadius, float ShadowDistance, float Rim);

public closed record RelightSource : IDomains<RelightSource> {
    public sealed record Headlight : RelightSource {
        public Angle Azimuth { get; init; } = Angle.FromDegrees(38);
        public Angle Elevation { get; init; } = Angle.FromDegrees(28);
    }

    public sealed record Directional(Vector3 Toward) : RelightSource;

    public sealed record Point([property: Description("World position in meters")] Vector3 Position) : RelightSource {
        public UnitsNet.Length Range { get; init; } = UnitsNet.Length.FromMeters(10);
    }

    public sealed record Document(Guid Light) : RelightSource {
        public UnitsNet.Length Range { get; init; } = UnitsNet.Length.FromMeters(10);
    }

    public sealed record Sun : RelightSource;

    public static Seq<DomainRule<RelightSource>> Domains { get; } = [
        DomainRule.Of(static (RelightSource source) => source.AngularRadius, static _ => Scale.Angle.Within(0d, double.Pi / 2d)),
        DomainRule.Of(static (RelightSource source) => source.ShadowDistance, static _ => Scale.Length.Above(0d)),
    ];

    public Unicolour Color { get; init; } = Css.White;

    [Range(0f, float.MaxValue)] public float Intensity { get; init; } = 1f;

    public Angle AngularRadius { get; init; } = Angle.FromDegrees(3);

    public UnitsNet.Length ShadowDistance { get; init; } = UnitsNet.Length.Zero;

    [Range(0f, 1f)] public float Rim { get; init; }

    internal Fin<RelightLamp> Lamp(EffectContext context, Camera camera)
        => from location in this switch {
            Headlight headlight => new Vector4(Vector3.TransformNormal(
                Vector3.Transform(Vector3.UnitZ, Quaternion.CreateFromYawPitchRoll((float)headlight.Azimuth.Radians, -(float)headlight.Elevation.Radians, 0f)),
                camera.ViewToWorld), 0f),
            Directional directional => new Vector4(directional.Toward, 0f),
            Point point => Located(new Vector4(point.Position, 1f), point.Range),
            Document document => context.Light(document.Light).Bind(value => Located(value, document.Range)),
            Sun => context.Lights.Bind(static lights => lights.Sun).ToFin(Fault.Of(ImagingReason.Missing, typeof(Sun))),
        }
           let radiance = context.Working.Linear(Color).AsVector3() * Intensity
           let radius = (float)AngularRadius.Radians
           let distance = (float)ShadowDistance.Meters
           from valid in Fault.Unless(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(location))
               && (location.W > 0f || location.AsVector3().LengthSquared() > 0f) && Vector3.AllWhereAllBitsSet(Vector3.IsFinite(radiance))
               && Intensity is >= 0f and < float.PositiveInfinity && radius is >= 0f and <= float.Pi / 2f
               && distance is >= 0f and < float.PositiveInfinity && Rim is >= 0f and <= 1f, ImagingReason.Range, this)
           select new RelightLamp(location.AsVector3(), location.W, radiance, radius, distance, Rim);

    private static Fin<Vector4> Located(Vector4 location, UnitsNet.Length range)
        => (location.W > 0f, (float)range.Meters) switch {
            (false, _) => location,
            (true, > 0f and < float.PositiveInfinity and var meters) => location with { W = meters },
            (true, _) => Fault.Of(ImagingReason.Range, range),
        };
}

public sealed record DepthRelight : IEffect<DepthRelight>, IDomains<DepthRelight> {
    public static Seq<DomainRule<DepthRelight>> Domains { get; } = [
        DomainRule.Of(static (DepthRelight state) => state.Discontinuity, static _ => Scale.Length.Above(0d)),
        DomainRule.Of(static (DepthRelight state) => state.ShadowBias, static _ => Scale.Length.Above(0d)),
    ];

    public static DepthRelight Default { get; } = new();

    public RelightSource Light { get; init; } = new RelightSource.Headlight { Intensity = 1.8f, ShadowDistance = UnitsNet.Length.FromMeters(3) };
    public Seq<RelightSource> AdditionalLights { get; init; }

    [Range(0f, 1f)] public float Roughness { get; init; } = 0.5f;
    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public float PriorIllumination { get; init; } = 1f;

    public UnitsNet.Length Discontinuity { get; init; } = UnitsNet.Length.FromMeters(1);
    public UnitsNet.Length ShadowBias { get; init; } = UnitsNet.Length.FromMillimeters(5);

    public EffectNeeds Needs
        => new() {
            Guides = [GuideRole.Depth],
            OptionalGuides = [GuideRole.Normal, GuideRole.Albedo],
            Lights = Light.Cons(AdditionalLights).Choose(static light => light is RelightSource.Document document ? Some(document.Light) : None).Distinct(),
        };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from depth in context.Required(GuideRole.Depth)
           from camera in context.View
           let discontinuity = (float)Discontinuity.Meters
           let bias = (float)ShadowBias.Meters
           from valid in Fault.Unless(discontinuity is > 0f and < float.PositiveInfinity && bias is >= 0f and < float.PositiveInfinity
               && Roughness is >= 0f and <= 1f && PriorIllumination is > 0f and < float.PositiveInfinity, ImagingReason.Range, this)
           from lamps in Light.Cons(AdditionalLights).Traverse(light => light.Lamp(context, camera)).As()
           select Some(context.Replacement(new Reprojection.Relight(
               input, depth, context.Guide(GuideRole.Normal), context.Guide(GuideRole.Albedo), camera, lamps, discontinuity, bias, Roughness, PriorIllumination)));
}

public sealed record CameraMotionBlur : IEffect<CameraMotionBlur>, IDomains<CameraMotionBlur> {
    public static Seq<DomainRule<CameraMotionBlur>> Domains { get; } = [
        DomainRule.Of(static (CameraMotionBlur state) => state.Interval, static _ => new Scale(new Notation.Time(NodaTime.Duration.FromMilliseconds(1))).Above(0d)),
        DomainRule.Of(static (CameraMotionBlur state) => state.Pan, static _ => Scale.Angle),
        DomainRule.Of(static (CameraMotionBlur state) => state.Tilt, static _ => Scale.Angle),
        DomainRule.Of(static (CameraMotionBlur state) => state.Discontinuity, static _ => Scale.Length.Above(0d)),
    ];

    public static CameraMotionBlur Default { get; } = new();

    public ShutterCurve Shutter { get; init; } = new(NodaTime.Duration.FromSeconds(1d / 48d));

    [Description("Time between this frame and the one before it")]
    public NodaTime.Duration Interval { get; init; } = NodaTime.Duration.FromSeconds(1d / 24d);

    [Description("Seconds from the first column and row to the last, as a rolling shutter reads them")]
    public Vector2 Readout { get; init; }

    public ShortSideLength MaximumRadius { get; init; } = ShortSideLength.Create(0.06f);
    public UnitsNet.Length Discontinuity { get; init; } = UnitsNet.Length.FromMeters(1);
    [Range(1, 256)] public int Taps { get; init; } = 24;
    [Range(1, 64)] public int Tile { get; init; } = 8;

    [Description("Camera pan used when the render has no previous camera")]
    public Angle Pan { get; init; } = Angle.FromDegrees(1.5);

    [Description("Camera tilt used when the render has no previous camera")]
    public Angle Tilt { get; init; } = Angle.Zero;

    [Description("Camera travel in local meters when the render has no previous camera")]
    public Vector3 Travel { get; init; }

    private bool Moving => (Shutter.Exposure != NodaTime.Duration.Zero || Readout != Vector2.Zero) && Taps is not 1 && (float)MaximumRadius > 0f;

    public EffectNeeds Needs => Moving ? new() { Guides = [GuideRole.Depth] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => !Moving
            ? Option<EffectResult>.None
            : from camera in context.View
              let previous = context.PreviousCamera.IfNone(() => camera with {
                  ViewToWorld = Matrix4x4.CreateFromYawPitchRoll((float)Pan.Radians, (float)Tilt.Radians, 0f)
                      * Matrix4x4.CreateTranslation(Travel) * camera.ViewToWorld,
              })
              from valid in Fault.Unless(float.IsFinite(previous.ViewToWorld.GetDeterminant()), ImagingReason.Range, this)
              from effect in camera == previous
                  ? Option<EffectResult>.None
                  : context.Required(GuideRole.Depth).Map(depth => Some(context.Replacement(
                      new Reprojection.Blur(input, context.Field(new Reprojection.Velocity(depth, camera, previous)), Shutter, Interval, MaximumRadius, Taps, Tile) {
                          Depth = depth, Discontinuity = (float)Discontinuity.Meters, Readout = Readout,
                      })))
              select effect;
}
