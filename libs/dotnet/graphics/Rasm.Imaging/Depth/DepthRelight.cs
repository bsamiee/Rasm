using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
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
