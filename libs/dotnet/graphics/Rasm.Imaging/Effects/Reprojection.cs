using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Reprojection : ProceduralField {
    public sealed record Relight(
        PixelPass Picture, PixelPass Depth, Option<PixelPass> Normal, Option<PixelPass> Albedo, Camera Camera,
        PixelTable Lights, float Discontinuity, float ShadowBias, float Roughness, float PriorIllumination) : Reprojection;

    public sealed record Blur(
        PixelPass Picture, PixelPass Depth, Camera Current, Camera Previous, float Discontinuity, float Shutter, float Radius, int Taps, int Tile) : Reprojection;
}

public closed record RelightSource : IDomains<RelightSource> {
    public static Seq<DomainRule<RelightSource>> Domains { get; } = [
        DomainRule.Of(static (RelightSource source) => source.AngularRadius, static _ => Scale.Angle.Within(0d, double.Pi / 2d)),
        DomainRule.Of(static (RelightSource source) => source.ShadowDistance, static _ => Scale.Length.Above(0d)),
    ];

    public Unicolour Color { get; init; } = Css.White;

    [Range(0f, float.MaxValue)] public float Intensity { get; init; } = 1f;

    public Angle AngularRadius { get; init; } = Angle.FromDegrees(3);

    public UnitsNet.Length ShadowDistance { get; init; } = UnitsNet.Length.Zero;

    [Range(0f, 1f)] public float Rim { get; init; }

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

    internal Fin<Seq<Vector4>> Table(EffectContext context, Camera camera)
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
           select Seq(location, new Vector4(radiance, radius), new Vector4(distance, Rim, 0f, 0f));

    private static Fin<Vector4> Located(Vector4 location, UnitsNet.Length range)
        => (location.W > 0f, (float)range.Meters) switch {
            (false, _) => location,
            (true, > 0f and < float.PositiveInfinity and var meters) => location with { W = meters },
            (true, _) => Fault.Of(ImagingReason.Range, range),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from depth in context.Required(GuideRole.Depth)
           from camera in context.View
           let discontinuity = (float)Discontinuity.Meters
           let bias = (float)ShadowBias.Meters
           from valid in Fault.Unless(discontinuity is > 0f and < float.PositiveInfinity && bias is >= 0f and < float.PositiveInfinity
               && Roughness is >= 0f and <= 1f && PriorIllumination is > 0f and < float.PositiveInfinity, ImagingReason.Range, this)
           from lights in Light.Cons(AdditionalLights).Traverse(light => light.Table(context, camera)).As()
           from table in PixelTable.Validated([.. lights.Bind(static row => row)], lights.Head.Map(static row => row.Count).IfNone(0))
           select Some(context.Picture(new Reprojection.Relight(
               input, depth, context.Guide(GuideRole.Normal), context.Guide(GuideRole.Albedo), camera, table, discontinuity, bias, Roughness, PriorIllumination)));
}

public sealed record CameraMotionBlur : IEffect<CameraMotionBlur>, IDomains<CameraMotionBlur> {
    public static Seq<DomainRule<CameraMotionBlur>> Domains { get; } = [
        DomainRule.Of(static (CameraMotionBlur state) => state.Shutter, static _ => Scale.Angle.Within(0d, double.Tau)),
        DomainRule.Of(static (CameraMotionBlur state) => state.Pan, static _ => Scale.Angle),
        DomainRule.Of(static (CameraMotionBlur state) => state.Tilt, static _ => Scale.Angle),
        DomainRule.Of(static (CameraMotionBlur state) => state.Discontinuity, static _ => Scale.Length.Above(0d)),
    ];

    public static CameraMotionBlur Default { get; } = new();

    public Angle Shutter { get; init; } = Angle.FromDegrees(180);
    public ShortSideLength MaximumRadius { get; init; } = ShortSideLength.Create(0.06f);
    public UnitsNet.Length Discontinuity { get; init; } = UnitsNet.Length.FromMeters(1);
    [Range(1, int.MaxValue)] public int Taps { get; init; } = 24;
    [Range(1, 4096)] public int Tile { get; init; } = 8;

    [Description("Camera pan used when the render has no previous camera")]
    public Angle Pan { get; init; } = Angle.FromDegrees(1.5);

    [Description("Camera tilt used when the render has no previous camera")]
    public Angle Tilt { get; init; } = Angle.Zero;

    [Description("Camera travel in local meters when the render has no previous camera")]
    public Vector3 Travel { get; init; }

    private bool Moving => Shutter != Angle.Zero && Taps is not 1 && (float)MaximumRadius > 0f;

    public EffectNeeds Needs => Moving ? new() { Guides = [GuideRole.Depth] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => !Moving
            ? Option<EffectResult>.None
            : from camera in context.View
              let previous = context.PreviousCamera.IfNone(() => camera with {
                  ViewToWorld = Matrix4x4.CreateFromYawPitchRoll((float)Pan.Radians, (float)Tilt.Radians, 0f)
                      * Matrix4x4.CreateTranslation(Travel) * camera.ViewToWorld,
              })
              let discontinuity = (float)Discontinuity.Meters
              let shutter = (float)(Shutter.Radians / double.Tau)
              let radius = (float)MaximumRadius.Pixels(context.Extent)
              from valid in Fault.Unless(discontinuity is > 0f and < float.PositiveInfinity && shutter is >= 0f and <= 1f
                  && radius is >= 0f and < float.PositiveInfinity && Taps > 1 && Tile is > 0 and <= 4096
                  && float.IsFinite(previous.ViewToWorld.GetDeterminant()), ImagingReason.Range, this)
              from effect in camera == previous
                  ? Option<EffectResult>.None
                  : context.Required(GuideRole.Depth).Map(depth =>
                      Some(context.Picture(new Reprojection.Blur(input, depth, camera, previous, discontinuity, shutter, radius, Taps, Tile))))
              select effect;
}
