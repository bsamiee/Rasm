using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Resources;
using System.Runtime.Intrinsics;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CloudCover(metal_cloud_parameters Form) {
    [Description("Travel of the clouds in meters a second, east and north")]
    public Vector2 Wind { get; init; } = new(6f, 0f);

    [Description("Width of a drop, large ones narrowing the silver rim")]
    public UnitsNet.Length Drop { get; init; } = UnitsNet.Length.FromMicrometers(14);

    [Description("Farthest distance drawn")]
    public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromKilometers(60);

    [Range(1, 128)] public int Samples { get; init; } = 96;

    [Description("Stages over which scattered light spreads")]
    [Range(0, 5)] public int Scatterings { get; init; } = 3;

    [Description("Cells across the volume that holds their shadow")]
    [Range(8, 256)] public int Cells { get; init; } = 96;

    public int Seed { get; init; }

    public static CloudCover Congestus => Named(nameof(Congestus));
    public static CloudCover Mediocris => Named(nameof(Mediocris));
    public static CloudCover Humilis => Named(nameof(Humilis));
    public static CloudCover Scud => Named(nameof(Scud));
    public static CloudCover Stratus => Named(nameof(Stratus));
    public static CloudCover Altocumulus => Named(nameof(Altocumulus));
    public static CloudCover Cirrus => Named(nameof(Cirrus));

    // --- [PRESETS]

    private static readonly JsonSerializerOptions s_fields = new(JsonSerializerOptions.Strict) { IncludeFields = true };

    private static readonly FrozenDictionary<string, metal_cloud_parameters> s_forms = Embedded();

    private static CloudCover Named(string name) => new(s_forms[name]);

    private static FrozenDictionary<string, metal_cloud_parameters> Embedded() {
        using Stream source = typeof(CloudCover).Assembly.GetManifestResourceStream("clouds.json") ?? throw new MissingManifestResourceException("clouds.json");
        JsonObject forms = JsonNode.Parse(source)?[nameof(metal_cloud_parameters)]?.AsObject() ?? throw new MissingManifestResourceException(nameof(metal_cloud_parameters));
        return forms.ToFrozenDictionary(static form => form.Key, form => Stated(form.Key).Deserialize<metal_cloud_parameters>(s_fields), StringComparer.OrdinalIgnoreCase);

        JsonObject Stated(string name) {
            JsonObject own = forms[name]?.AsObject() ?? throw new MissingManifestResourceException(name);
            JsonObject held = own["base"] is { } standing ? Stated(standing.GetValue<string>()) : [];
            return own.Where(static member => member.Key is not "base").Aggregate(held, static (sum, member) => {
                sum[member.Key] = member.Value is JsonArray { Count: 2 } pair ? new JsonObject { ["X"] = pair[0]?.DeepClone(), ["Y"] = pair[1]?.DeepClone() } : member.Value?.DeepClone();
                return sum;
            });
        }
    }
}

public sealed record Sky : IEffect<Sky>, IDomains<Sky> {
    public static Seq<DomainRule<Sky>> Domains { get; } = [
        DomainRule.Of(static (Sky state) => state.Altitude, static _ => Scale.Length.Above(0d)),
    ];

    public static Sky Default { get; } = new();
    public static Sky Overcast { get; } = new() { Haze = 3f, Clouds = Some(CloudCover.Stratus) };
    public static Sky Fair { get; } = new() { Clouds = Some(CloudCover.Humilis) };
    public static Sky Towering { get; } = new() { Clouds = Some(CloudCover.Congestus) };
    public static Sky Evening { get; } = new() { Sun = new Vector3(-0.94f, 0.33f, 0.07f), Haze = 1.6f, Clouds = Some(CloudCover.Altocumulus) };

    [Description("Direction toward the sun in world space")]
    public Vector3 Sun { get; init; } = new(-0.45f, -0.55f, 0.7f);

    [Description("Light of the sun above the air in linear Rec.709")]
    public Vector3 Sunlight { get; init; } = new(1.474f, 1.8504f, 1.91198f);

    [Description("Stops the whole sky gains")]
    [Range(-16d, 16d)] public float Radiance { get; init; }

    [Description("Share of haze against clear air")]
    [Range(0d, 20d)] public float Haze { get; init; } = 1f;

    [Description("Share of light the ground sends back")]
    public Vector3 Ground { get; init; } = new(0.3f);

    [Description("Height of the place above sea level")]
    public UnitsNet.Length Altitude { get; init; }

    [Description("Half the angle the sun covers")]
    public Angle SolarRadius { get; init; } = Angle.FromDegrees(0.2665);

    [Description("Darkening of the sun toward its rim")]
    [Range(0d, 1d)] public float Limb { get; init; } = 0.6f;

    [Description("Draws the air between the camera and the scene")]
    public bool Distance { get; init; } = true;

    [Range(1, 256)] public int Samples { get; init; } = 32;

    public Option<CloudCover> Clouds { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => new EffectNeeds { Guides = [PlaneRole.Depth] } + (Clouds.Exists(static cover => cover.Wind != Vector2.Zero) ? Clock.Needs : EffectNeeds.None);

    private Fin<Unit> Valid
        => Fault.Unless(
            Sun.LengthSquared() > 0f && float.IsFinite(Radiance) && Haze is >= 0f and <= 20f && Limb is >= 0f and <= 1f && Samples is >= 1 and <= 256 && SolarRadius > Angle.Zero
                && Clouds.ForAll(static cover => cover.Samples is >= 1 and <= 128 && cover.Scatterings is >= 0 and <= 5 && cover.Cells is >= 8 and <= 256),
            ImagingReason.Range, this);

    [Description("Light from every direction, clouds included, for lighting a scene. Equirectangular, with the world's first axis in the middle and the second to its left")]
    public Fin<Picture> Panorama(PixelExtent extent, Option<NodaTime.Duration> time = default)
        => from valid in Valid
           from shape in Fault.Unless(extent.Width == 2 * extent.Height, ImagingReason.Range, extent)
           from unbounded in Picture.Table([new Vector4(float.PositiveInfinity)])
           let context = new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Time = time }
           let camera = new Camera(new Matrix4x4(0f, 0f, 1f, 0f, 0f, 1f, 0f, 0f, -1f, 0f, 0f, 0f, 0f, 0f, 0f, 1f), new Projection.Equirectangular(extent), None)
           let air = Air(0f)
           let clear = context.Field(new ProceduralField.ClearSky(air, camera, Limb)).Opaque
           select Clouds.Map(clouds => Decked(clear, Layer(clouds, Clock.At(context).Time.TotalSeconds, Vector3.Zero), air, camera, unbounded, clouds.Cells, context)).IfNone(clear);

    private static Picture Decked(Picture behind, metal_cloud_layer deck, shader_sky_air air, Camera camera, Picture depth, int cells, EffectContext context)
        => BlendingMode.Normal.Layered(behind, context.Field(new ProceduralField.CloudDeck(deck, air, camera, depth, cells)), 1f, []);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from valid in Valid
           from camera in context.View
           from depth in context.Required(PlaneRole.Depth)
           let upright = camera with { ViewToWorld = camera.ViewToWorld * s_upright }
           let air = Air(float.Max(camera.ViewToWorld.Translation.Z, 0f))
           let cover = Clouds.Map(clouds => Layer(clouds, Clock.At(context).Time.TotalSeconds, camera.ViewToWorld.Translation))
           let cells = Clouds.Map(static clouds => clouds.Cells).IfNone(0)
           from open in Coverage.Sky.Masks(input, context)
           from solid in new Coverage(new CoverageLayer(CoverageSource.Sky.Default) { Inverted = true }).Masks(input, context)
           let behind = BlendingMode.Normal.Mixed(input, context.Field(new ProceduralField.ClearSky(air, upright, Limb)).Opaque, 1f, open).IfNone(input)
           let layers = context.Field(new ProceduralField.AirLayer(air, cover, upright, depth, cells))
           let far = Distance
               ? BlendingMode.Add.Composite(
                   BlendingMode.Multiply.Mixed(behind, new Picture.Generated(context.Extent, new ProceduralField.Slice(layers, 1)).Opaque, 1f, solid).IfNone(behind),
                   new Picture.Generated(context.Extent, new ProceduralField.Slice(layers, 0)).Opaque, 1f, solid, AlphaComposition.Light)
               : behind
           select Some<EffectResult>(cover.Map(deck => Decked(far, deck, air, upright, depth, cells, context)).IfNone(far));

    private static readonly uint s_clouds = HashSeed.Named("cloud-cover");
    private static readonly Matrix4x4 s_upright = new(1f, 0f, 0f, 0f, 0f, 0f, -1f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 0f, 1f);

    private shader_sky_air Air(float height)
        => new() {
            medium = new shader_sky_medium {
                ground = Ground.AsVector128(), rayleigh = Vector128.Create(5.802e-6f, 13.558e-6f, 33.1e-6f, 0f), ozone = Vector128.Create(0.65e-6f, 1.881e-6f, 0.085e-6f, 0f),
                scale_heights = Vector64.Create(8000f, 1200f), ozone_layer = Vector64.Create(25000f, 15000f), aerosol = Haze * Vector64.Create(3.65e-6f, 3.996e-6f),
                planet_radius = 6.36e6f, atmosphere_height = 1e5f, aerosol_asymmetry = 0.76f,
            },
            irradiance = (Sunlight * float.Exp2(Radiance)).AsVector128(), sun = Vector3.Normalize(Vector3.TransformNormal(Sun, s_upright)).AsVector128(),
            altitude = (float)Altitude.Meters + height, solar_radius = (float)SolarRadius.Radians, samples = (uint)Samples,
        };

    private static metal_cloud_layer Layer(CloudCover cover, double seconds, Vector3 eye)
        => new() {
            cloud = cover.Form, march = new metal_march_parameters { samples = (uint)cover.Samples, octaves = (uint)cover.Scatterings, growth = 1.5f, cutoff = 0.005f },
            travel = new Vector2((float)(cover.Wind.X * seconds) - eye.X, eye.Y - (float)(cover.Wind.Y * seconds)), diameter = (float)cover.Drop.Meters, reach = (float)cover.Reach.Meters,
            shadow_steps = 24u, near_steps = 4u, shadow_growth = 2f, seed = new metal_seed_parameters { seed = cover.Seed, stream = s_clouds },
        };
}
