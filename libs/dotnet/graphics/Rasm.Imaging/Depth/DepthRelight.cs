using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Lamp in the world. Without a range, Place is the direction toward it")]
public readonly record struct RelightLamp(Vector3 Place, float Range, Vector3 Radiance, float AngularRadius, float ShadowDistance, float Rim);

public closed record RelightSource {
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

    public Unicolour Color { get; init; } = Css.White;

    [Range(0f, float.MaxValue), Usual(0d, 4d)] public float Intensity { get; init; } = 1f;

    [Range(0d, double.Pi / 2d)] public Angle AngularRadius { get; init; } = Angle.FromDegrees(3);

    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length ShadowDistance { get; init; } = UnitsNet.Length.Zero;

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

[Description("Light already on a scene, as a share of the full light")]
public closed record PresentLight {
    [Description("An old lamp drawn over a white scene, 1 where nothing shades it")]
    public sealed record Stated(Picture Picture) : PresentLight;

    [Description("Places of one hue are compared, and the brightest of them count as fully lit. Two paints of one hue read as light and shade")]
    public sealed record Estimated(
        [property: Description("Distance over which they are compared, in short sides of the picture"), Range(0f, 2f), Usual(0.1d, 0.6d)] float Reach = 0.4f,
        [property: Description("Difference of hue and chroma at which two places stop counting as one substance"), Range(0.001f, 1f), Usual(0.03d, 0.12d)] float Likeness = 0.08f,
        [property: Range(1, 256)] int Taps = 96) : PresentLight;
}

public sealed record DepthRelight : IEffect<DepthRelight> {
    public static DepthRelight Default { get; } = new();

    public RelightSource Light { get; init; } = new RelightSource.Headlight { Intensity = 1.8f, ShadowDistance = UnitsNet.Length.FromMeters(3) };
    public Seq<RelightSource> AdditionalLights { get; init; }

    [Range(0f, 1f)] public float Roughness { get; init; } = 0.5f;
    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public float PriorIllumination { get; init; } = 1f;

    [Description("Share of the old light that stays with its shadows. 1 adds the lamps to the scene, 0 evens the old light out first")]
    [Range(0f, 1f)] public float Retained { get; init; } = 1f;

    [Description("Share of the full light left everywhere once the old light is evened out")]
    [Range(0f, 1f)] public float Ambient { get; init; } = 1f;

    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Discontinuity { get; init; } = UnitsNet.Length.FromMeters(1);
    [Range(0d, double.PositiveInfinity)] public UnitsNet.Length ShadowBias { get; init; } = UnitsNet.Length.FromMillimeters(5);

    public EffectNeeds Needs
        => new() {
            Guides = [PlaneRole.Depth],
            OptionalGuides = [PlaneRole.Normal, PlaneRole.Albedo],
            Lights = Light.Cons(AdditionalLights).Choose(static light => light is RelightSource.Document document ? Some(document.Light) : None).Distinct(),
        };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from depth in context.Required(PlaneRole.Depth)
           from camera in context.View
           let discontinuity = (float)Discontinuity.Meters
           let bias = (float)ShadowBias.Meters
           from valid in Fault.Unless(discontinuity is > 0f and < float.PositiveInfinity && bias is >= 0f and < float.PositiveInfinity
               && Roughness is >= 0f and <= 1f && Retained is >= 0f and <= 1f && Ambient is >= 0f and <= 1f && PriorIllumination is > 0f and < float.PositiveInfinity, ImagingReason.Range, this)
           from lamps in Light.Cons(AdditionalLights).Traverse(light => light.Lamp(context, camera)).As()
           select Some(context.Replacement(new Reprojection.Relight(
               input, depth, context.Guide(PlaneRole.Normal), context.Guide(PlaneRole.Albedo), camera, lamps, discontinuity, bias, Roughness, PriorIllumination) {
               Retained = Retained, Ambient = Ambient, Present = Retained < 1f ? Some<PresentLight>(new PresentLight.Estimated()) : None,
           }));
}
