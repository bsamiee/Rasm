using System.Numerics;
using System.Runtime.Intrinsics;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using static Rasm.Imaging.Shading.ShadingTypes;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct CoatFinish(Vector3 Tint, float Weight, float Index, float Darkening) {
    internal const float UsualIndex = 1.5f;

    internal static CoatFinish Of(material_texel texel)
        => new(texel.surface.coat.AsVector3(), texel.surface.coat[3], texel.surface.coat_ior, texel.surface.coat_darkening);

    internal static Option<CoatFinish> Stated(MaterialValues values)
        => Some(Of(values.Texel)).Filter(_ => values.Includes(material_property.coat_ior) && values.Includes(material_property.coat_darkening) && material_property.coat.Lanes.Take(3).All(values.Lanes.Contains));

    internal static CoatFinish Plain(float weight) => new(Vector3.One, weight, UsualIndex, 0f);

    internal float Trapped => surface_coat_trap(Index);

    internal float Cover(float index) => surface_coat_cover(Weight, Index, index);

    internal CoatFinish Covering(float cover, float index) => float.Abs(Cover(index) - cover) < 1e-3f ? this : this with { Weight = cover >= 1f ? 1f : surface_coat_cover(cover, index, Index) };

    internal Vector3 Veil(Vector3 substrate) {
        (float weight, float darkening, float trapped) = (Weight, Darkening, Trapped);
        return new Vector3(At(substrate.X, Tint.X), At(substrate.Y, Tint.Y), At(substrate.Z, Tint.Z));

        float At(float light, float tint) => surface_coat_veil(light, tint, weight, darkening, trapped);
    }

    internal Vector3 Unveiled(Vector3 seen) {
        (float weight, float darkening, float trapped) = (Weight, Darkening, Trapped);
        return weight is 0f || (darkening is 0f && Tint == Vector3.One) ? seen : new Vector3(At(seen.X, Tint.X), At(seen.Y, Tint.Y), At(seen.Z, Tint.Z));

        float At(float light, float tint) => surface_coat_unveil(light, tint, weight, darkening, trapped);
    }

    internal Vector3 Filter => Vector3.Lerp(Vector3.One, Tint, Weight);
}

internal readonly record struct MetallicRoughness {
    public Vector3 Matte { get; init; }
    public Vector3 Body { get; init; }
    public Vector3 Metal { get; init; }
    public float Metalness { get; init; }
    public Vector3 Reflectance { get; init; }
    public float Index { get; init; }
    public float Opacity { get; init; }
    public float Roughness { get; init; }
    public Vector2 Stretch { get; init; }
    public Vector2 Slope { get; init; }
    public Vector2 CoatSlope { get; init; }
    public float Visibility { get; init; }
    public CoatFinish Coat { get; init; }
    public float CoatRoughness { get; init; }
    public float Transmission { get; init; }
    public Vector3 Attenuation { get; init; }
    public float Depth { get; init; }
    public float Dispersion { get; init; }
    public float Thickness { get; init; }
    public float ThinWall { get; init; }
    public float Passed { get; init; }
    public Vector3 PassedColor { get; init; }
    public Vector3 Sheen { get; init; }
    public float SheenRoughness { get; init; }
    public float Film { get; init; }
    public float FilmThickness { get; init; }
    public float FilmIndex { get; init; }
    public float Retroreflection { get; init; }
    public Vector3 Emission { get; init; }
    public float Height { get; init; }

    public Vector3 Color => Vector3.Lerp(Body, Metal, Metalness);

    // --- [LOWERING]

    public static MetallicRoughness Of(material_texel texel) {
        metal_surface_properties surface = texel.surface;
        CoatFinish coat = CoatFinish.Of(texel);
        (float metalness, float transmission, float subsurface) = (surface.conductor[3], surface.transmission[3], surface.subsurface[3]);
        float passed = surface_sheet_pass(surface.thin_wall, subsurface, surface.subsurface_radius[3]);
        Vector3 scattered = surface.subsurface.AsVector3();
        Vector3 pigment = surface.@base.AsVector3() * surface.@base[3] * surface.Returned;
        Vector3 clear = surface is { transmission_depth: > 0f, thin_wall: < 1f } ? Vector3.One : surface.transmission.AsVector3();
        Vector3 matte = new(Reflected(pigment.X, scattered.X), Reflected(pigment.Y, scattered.Y), Reflected(pigment.Z, scattered.Z));
        Vector3 body = Vector3.Lerp(matte, clear, transmission);
        Vector3 metal = surface.conductor.AsVector3() * surface.conductor_weight;
        Vector3 veil = coat.Veil(Vector3.Lerp(body, metal, metalness));
        float reflectance = surface_index_reflect(surface_index_cover(surface.ior, coat.Weight, coat.Index));
        float coatRoughness = surface_roughness_spread(surface.coat_roughness, texel.coat_slope_variance, 0f, 0f);
        material_highlight highlight = surface.Highlight;
        float roughness = surface_roughness_spread(highlight.roughness, texel.slope_variance, coat.Weight, coatRoughness);
        return new MetallicRoughness {
            Matte = matte * veil,
            Body = body * veil,
            Metal = metal * veil,
            Metalness = metalness,
            Reflectance = Vector3.Min(surface.specular.AsVector3() * (surface.specular[3] * reflectance), Vector3.One) * veil,
            Index = surface.ior,
            Opacity = surface.opacity,
            Roughness = roughness,
            Stretch = Shared((highlight.moment * Fourth(highlight.roughness)) + texel.slope_covariance, Fourth(roughness)),
            Slope = texel.slope,
            CoatSlope = texel.coat_slope,
            Visibility = texel.visibility,
            Coat = coat,
            CoatRoughness = coatRoughness,
            Transmission = transmission,
            Attenuation = surface.transmission.AsVector3(),
            Depth = surface.transmission_depth,
            Dispersion = surface.dispersion,
            Thickness = surface.thickness > 0f ? surface.thickness : surface.transmission_depth,
            ThinWall = surface.thin_wall,
            Passed = passed,
            PassedColor = scattered * coat.Filter,
            Sheen = surface.fuzz.AsVector3() * surface.fuzz[3],
            SheenRoughness = surface_fuzz_sheen(surface.fuzz_roughness),
            Film = surface.film_weight,
            FilmThickness = surface.film_thickness,
            FilmIndex = surface.film_ior,
            Retroreflection = surface.retroreflection,
            Emission = surface.emission.AsVector3() * surface.emission[3] * coat.Filter,
            Height = texel.coat_height,
        };

        float Reflected(float light, float below) => surface_body_reflect(light, below, subsurface, passed);
    }

    // --- [RAISING]

    public material_texel Texel(bool known) {
        CoatFinish coat = Coat;
        Vector3 seen = Color;
        Vector3 own = Vector3.Min(coat.Unveiled(seen), Vector3.One);
        Vector3 veil = new(Ratio(seen.X, own.X, 1f), Ratio(seen.Y, own.Y, 1f), Ratio(seen.Z, own.Z, 1f));
        float facing = surface_index_reflect(known ? surface_index_cover(Index, coat.Weight, coat.Index) : Index);
        Vector3 specular = new(Ratio(Reflectance.X, veil.X * facing, 1f), Ratio(Reflectance.Y, veil.Y * facing, 1f), Ratio(Reflectance.Z, veil.Z * facing, 1f));
        float strongest = Largest(specular);
        float roughness = surface_roughness_gather(Roughness, coat.Weight, CoatRoughness);
        Vector2 stretch = Shared(Stretch * Fourth(Roughness), Fourth(roughness));
        float fuzz = Largest(Sheen);
        Vector3 filter = Vector3.Max(coat.Filter, new Vector3(1e-6f));
        Vector3 emitted = Emission / filter;
        float light = Largest(emitted);
        bool sheet = Passed > 0f;
        return material_texel.Unformed with {
            surface = material_texel.Unformed.surface with {
                @base = own.AsVector128().WithElement(3, 1f),
                conductor = Vector128.Create(own.X, own.Y, own.Z, Metalness),
                specular = Tint(specular, strongest),
                roughness = roughness,
                ior = float.Min(!known && strongest > 1f ? surface_reflectance_index(facing * strongest) : Index, material_property.specular_ior.Channel.Most),
                anisotropy = Vector64.Create(stretch.X, stretch.Y),
                retroreflection = Retroreflection,
                opacity = Opacity,
                transmission = Vector3.Min(Transmission > 0f && Depth <= 0f ? own : Attenuation, Vector3.One).AsVector128().WithElement(3, Transmission),
                transmission_depth = Depth,
                dispersion = float.Min(Dispersion, material_property.dispersion.Channel.Most),
                thickness = Thickness,
                thin_wall = float.Max(ThinWall, sheet ? 1f : 0f),
                subsurface = Vector3.Min(sheet ? PassedColor / filter : Vector3.One, Vector3.One).AsVector128().WithElement(3, Passed),
                subsurface_radius = material_texel.Unformed.surface.subsurface_radius.WithElement(3, sheet ? 1f : 0f),
                coat = Vector128.Create(coat.Tint.X, coat.Tint.Y, coat.Tint.Z, coat.Weight),
                coat_roughness = CoatRoughness,
                coat_ior = coat.Index,
                coat_darkening = coat.Darkening,
                fuzz = Tint(Sheen, fuzz),
                fuzz_roughness = surface_sheen_fuzz(SheenRoughness),
                film_weight = Film,
                film_thickness = FilmThickness,
                film_ior = FilmIndex,
                emission = (light > 0f ? emitted / light : Vector3.One).AsVector128().WithElement(3, light),
            },
            slope = Slope,
            coat_slope = CoatSlope,
            visibility = Visibility,
            height = Height,
            coat_height = Height,
        };
    }

    internal static (Vector3 Color, float Metalness) Divided(Vector3 diffuse, Vector3 specular) {
        const float Usual = 0.04f;
        (float light, float facing) = (Largest(diffuse), Largest(specular));
        float linear = light + facing - (2f * Usual);
        float metalness = facing <= Usual ? 0f : float.Clamp((float.Sqrt((linear * linear) - (4f * Usual * (Usual - facing))) - linear) / (2f * Usual), 0f, 1f);
        Vector3 body = metalness < 1f ? diffuse / (1f - metalness) : specular;
        Vector3 metal = metalness > 0f ? (specular - new Vector3(Usual * (1f - metalness))) / metalness : body;
        return (Vector3.Clamp(Vector3.Lerp(body, metal, metalness), Vector3.Zero, Vector3.One), metalness);
    }

    // --- [ARITHMETIC]

    internal static Vector2 SlopeOf(Vector3 normal) => new Vector2(-normal.X, normal.Y) / float.Max(normal.Z, 1e-3f);

    internal static Vector3 NormalOf(Vector2 slope) => Vector3.Normalize(new Vector3(-slope.X, slope.Y, 1f));

    internal static float Largest(Vector3 color) => float.Max(color.X, float.Max(color.Y, color.Z));

    private static Vector128<float> Tint(Vector3 color, float strongest)
        => (strongest > 0f ? color / strongest : Vector3.One).AsVector128().WithElement(3, float.Min(strongest, 1f));

    private static float Ratio(float part, float whole, float absent) => whole > 0f ? part / whole : absent;

    private static float Fourth(float value) => value * value * (value * value);

    private static Vector2 Moment(Vector64<float> moment) => new(moment[0], moment[1]);

    private static Vector2 Shared(Vector2 moment, float whole) {
        Vector2 share = whole > 0f ? moment / whole : Vector2.Zero;
        float length = share.Length();
        return length > 0.9999f ? share * (0.9999f / length) : share;
    }
}
