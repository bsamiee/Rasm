using System.Collections.Generic;
using System.Numerics;
using System.Runtime.Intrinsics;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using UnitsNet;
using static Rasm.Imaging.Shading.ShadingTypes;
using static Rasm.Materials.MaterialTypes;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

internal static class SurfaceExchange {
    extension(material_exchange surface) {
        internal Vector3 Color => Vector3.Lerp(surface.body, surface.metal, surface.metalness);
    }
}

internal sealed record SurfaceModel(
    Func<material_texel, Func<string, Vector4>, Option<metal_surface_properties>, material_texel> Raise, Seq<material_property> Always, params Seq<(string Port, Seq<material_property> Properties)> Given) {
    internal const string GltfName = "gltf_pbr";
    internal const string SpecularGlossinessName = "specular_glossiness";
    internal const string PreviewName = "UsdPreviewSurface";
    internal const string FilmThickness = "thin_film_thickness";
    internal const float GltfCoatIndex = 1.5f;
    private const float UsualReflectance = 0.04f;

    private static readonly Seq<material_property> s_coat = [
        material_property.coat, material_property.coat_roughness, material_property.coat_ior, material_property.coat_darkening, material_property.coat_slope,
    ];
    private static readonly Seq<material_property> s_seen = [
        material_property.@base, material_property.conductor, material_property.specular, material_property.specular_roughness, material_property.specular_ior, material_property.geometry_opacity,
        material_property.slope, material_property.visibility,
    ];
    private static readonly SurfaceModel s_openPbr = new(static (start, port, _) => OpenPbr(start, port), FidelityTable.OpenPbr.Own.Filter(static property => property is not (
        material_property.height or material_property.coat_height or material_property.haze or material_property.haze_roughness or material_property.haze_anisotropy or material_property.haze_within)).Strict());
    private static readonly SurfaceModel s_gltf = new(Gltf, s_seen,
        ("anisotropy_strength", [material_property.anisotropy]), ("emissive", [material_property.emission]), ("retroreflection", [material_property.retroreflection]), ("clearcoat", s_coat),
        ("transmission", [material_property.transmission, material_property.transmission_depth, material_property.dispersion, material_property.thickness, material_property.geometry_thin_walled]),
        ("diffuse_transmission", [material_property.subsurface, material_property.subsurface_scatter_anisotropy, material_property.geometry_thin_walled]),
        ("sheen_color", [material_property.fuzz, material_property.fuzz_roughness]),
        ("iridescence", [material_property.thin_film_weight, material_property.thin_film_thickness, material_property.thin_film_ior]));

    internal static FrozenDictionary<string, SurfaceModel> Listed { get; } = new Dictionary<string, SurfaceModel>(StringComparer.Ordinal) {
        ["open_pbr_surface"] = s_openPbr,
        ["standard_surface"] = s_openPbr with { Raise = static (start, port, _) => OpenPbr(start, name => Standard(port, name)) },
        [GltfName] = s_gltf,
        [SpecularGlossinessName] = s_gltf with { Raise = SpecularGlossiness },
        [PreviewName] = new(Preview, s_seen.Add(material_property.transmission), ("clearcoat", s_coat), ("displacement", [material_property.height]), ("emissiveColor", [material_property.emission])),
    }.ToFrozenDictionary(StringComparer.Ordinal);

    internal Seq<material_property> Stated(Func<string, bool> gives) => Always + Given.Filter(row => gives(row.Port)).Bind(static row => row.Properties);

    // --- [OPEN_PBR]

    private static material_texel OpenPbr(material_texel start, Func<string, Vector4> port) {
        float metal = Share(port("base_metalness"));
        Vector4 normal = port("geometry_normal");
        Vector4 outer = port("geometry_coat_normal");
        (Vector3 clear, float depth) = (Weighted(port("transmission_color"), Vector4.One).AsVector3(), float.Max(port("transmission_depth").X, 0f));
        Vector3 optical = MaterialX.Each(Vector3.Max(clear, new Vector3(float.ScaleB(1f, -126))), static lane => -float.Log(lane));
        Vector3 scattered = port("transmission_scatter").AsVector3();
        float abbe = port("transmission_dispersion_abbe_number").X;
        Vector4 specular = Weighted(port("specular_color"), port("specular_weight"));
        Vector4 matte = Weighted(port("base_color"), port("base_weight"));
        Vector3 reflecting = Vector3.Clamp(port("base_color").AsVector3() * port("base_weight").X, Vector3.Zero, new Vector3(1.1f));
        return start with {
            surface = start.surface with {
                @base = matte.AsVector128(),
                conductor = new Vector4(metal > 0f ? reflecting : Vector3.One, metal).AsVector128(),
                edge = metal > 0f ? specular.AsVector3() : Vector3.One,
                conductor_weight = metal > 0f ? specular.W : 1f,
                diffuse_roughness = Share(port("base_diffuse_roughness")),
                specular = specular.AsVector128(),
                roughness = Share(port("specular_roughness")),
                ior = float.Clamp(port("specular_ior").X, 1f, 5f),
                anisotropy = Stretched(port("specular_roughness_anisotropy"), port("geometry_tangent"), normal),
                transmission = Weighted(port("transmission_color"), port("transmission_weight")).AsVector128(),
                transmission_depth = depth,
                scattering = new Vector4(depth > 0f ? new Vector3(Part(scattered.X, optical.X), Part(scattered.Y, optical.Y), Part(scattered.Z, optical.Z)) : Vector3.Zero, port("transmission_scatter_anisotropy").X).AsVector128(),
                dispersion = abbe > 0f ? float.Clamp(port("transmission_dispersion_scale").X / abbe, 0f, 0.2f) : 0f,
                thin_wall = Share(port("geometry_thin_walled")),
                subsurface = Weighted(port("subsurface_color"), port("subsurface_weight")).AsVector128(),
                subsurface_radius = new Vector4(Vector3.Max(port("subsurface_radius_scale").AsVector3() * port("subsurface_radius").X, Vector3.Zero), port("subsurface_scatter_anisotropy").X).AsVector128(),
                coat = Weighted(port("coat_color"), port("coat_weight")).AsVector128(),
                coat_roughness = Share(port("coat_roughness")),
                coat_ior = float.Clamp(port("coat_ior").X, 1f, 5f),
                coat_anisotropy = Stretched(port("coat_roughness_anisotropy"), port("geometry_coat_tangent"), outer),
                coat_darkening = Share(port("coat_darkening")),
                fuzz = Weighted(port("fuzz_color"), port("fuzz_weight")).AsVector128(),
                fuzz_roughness = Share(port("fuzz_roughness")),
                film_weight = Share(port("thin_film_weight")),
                film_thickness = float.Max(port(FilmThickness).X, 0f),
                film_ior = float.Clamp(port("thin_film_ior").X, 1f, 5f),
                emission = new Vector4(Vector3.Max(port("emission_color").AsVector3(), Vector3.Zero), float.Max(port("emission_luminance").X, 0f)).AsVector128(),
                opacity = Share(port("geometry_opacity")),
            },
            slope = SlopeOf(normal),
            coat_slope = SlopeOf(outer),
        };

        static float Part(float scattering, float extinction) => extinction > 0f ? float.Clamp(scattering / extinction, 0f, 1f) : 0f;
    }

    private static Vector64<float> Stretched(Vector4 strength, Vector4 tangent, Vector4 normal) {
        Vector3 facing = Unit(normal);
        Vector3 across = Vector3.Normalize(Vector3.UnitX - (facing * facing.X));
        Vector3 along = Vector3.Cross(facing, across);
        float turn = float.Atan2(Vector3.Dot(tangent.AsVector3(), along), Vector3.Dot(tangent.AsVector3(), across));
        return metal_surface_properties.SlopeMoment(Share(strength), Angle.FromRadians(-turn));
    }

    // --- [STANDARD_SURFACE]

    private static Vector4 Standard(Func<string, Vector4> port, string name) => name switch {
        "base_weight" => port("base"),
        "base_metalness" => port("metalness"),
        "base_diffuse_roughness" => port("diffuse_roughness"),
        "specular_weight" => port("specular"),
        "specular_roughness" => Widened(port("specular_roughness").X, port("specular_anisotropy").X),
        "specular_ior" => port("specular_IOR"),
        "specular_roughness_anisotropy" => port("specular_anisotropy"),
        "transmission_weight" => port("transmission"),
        "transmission_dispersion_scale" => new Vector4(port("transmission_dispersion").X > 0f ? 1f : 0f),
        "transmission_dispersion_abbe_number" => port("transmission_dispersion"),
        "subsurface_weight" => port("subsurface"),
        "subsurface_radius" => port("subsurface_scale"),
        "subsurface_radius_scale" => port("subsurface_radius"),
        "subsurface_scatter_anisotropy" => port("subsurface_anisotropy"),
        "fuzz_weight" => port("sheen"),
        "fuzz_color" => port("sheen_color"),
        "fuzz_roughness" => new Vector4(surface_sheen_fuzz(Share(port("sheen_roughness")))),
        "coat_weight" => port("coat"),
        "coat_roughness" => Widened(port("coat_roughness").X, port("coat_anisotropy").X),
        "coat_ior" => port("coat_IOR"),
        "coat_roughness_anisotropy" => port("coat_anisotropy"),
        "coat_darkening" => Vector4.Zero,
        "thin_film_weight" => new Vector4(port(FilmThickness).X > 0f ? 1f : 0f),
        FilmThickness => port(FilmThickness) / 1000f,
        "thin_film_ior" => port("thin_film_IOR"),
        "emission_luminance" => port("emission"),
        "geometry_opacity" => new Vector4(Vector3.Dot(port("opacity").AsVector3(), new Vector3(1f / 3f))),
        "geometry_thin_walled" => port("thin_walled"),
        "geometry_normal" => port("normal"),
        "geometry_coat_normal" => port("coat_normal"),
        "geometry_tangent" => Turned(port("tangent"), port("normal"), port("specular_rotation").X),
        "geometry_coat_tangent" => Turned(port("tangent"), port("coat_normal"), port("coat_rotation").X),
        _ => port(name),
    };

    private static Vector4 Widened(float roughness, float anisotropy) {
        float narrowing = 1f - float.Clamp(anisotropy, 0f, 0.98f);
        return new Vector4(roughness * float.Pow(0.5f * (narrowing + (1f / narrowing)), 0.25f));
    }

    private static Vector4 Turned(Vector4 tangent, Vector4 normal, float turns)
        => new(Vector3.Transform(tangent.AsVector3(), Quaternion.CreateFromAxisAngle(Unit(normal), float.Tau * turns)), 0f);

    // --- [GLTF]

    private static material_texel Gltf(material_texel start, Func<string, Vector4> port, Option<metal_surface_properties> coated) {
        (float index, float facing) = port("ior").X is > 0f and var stated ? (float.Max(stated, 1f), surface_index_reflect(float.Max(stated, 1f))) : (GltfCoatIndex, 1f);
        (float narrow, float elongation, float distance) = (Share(port("roughness")), port("anisotropy_strength").X, port("attenuation_distance").X);
        (float transmission, float thickness) = (Share(port("transmission")), port("thickness").X);
        (float sin, float cos) = float.SinCos(-2f * port("anisotropy_rotation").X);
        Vector3 color = port("base_color").AsVector3();
        material_texel raised = Raised(new material_exchange {
            body = color,
            metal = color,
            metalness = Share(port("metallic")),
            index = index,
            reflectance = Vector3.Min(port("specular_color").AsVector3() * facing, Vector3.One) * port("specular").X,
            opacity = (port("alpha_mode").X, port("alpha").X) switch { (0f, _) => 1f, (1f, var alpha) => alpha >= port("alpha_cutoff").X ? 1f : 0f, (_, var alpha) => alpha },
            roughness = surface_elongation_roughness(narrow, elongation),
            stretch = surface_elongation_stretch(narrow, elongation) * new Vector2(cos, sin),
            slope = SlopeOf(port("normal")),
            coat_slope = SlopeOf(port("clearcoat_normal")),
            visibility = Share(port("occlusion")),
            coat = Share(port("clearcoat")),
            coat_index = GltfCoatIndex,
            coat_roughness = Share(port("clearcoat_roughness")),
            transmission = transmission,
            attenuation = port("attenuation_color").AsVector3(),
            depth = float.IsFinite(distance) ? distance : 0f,
            dispersion = port("dispersion").X / GltfAsset.AbbeOfUnitDispersion,
            thickness = thickness,
            passed = port("diffuse_transmission").X,
            passing = port("diffuse_transmission_color").AsVector3(),
            sheen = port("sheen_color").AsVector3(),
            sheen_roughness = Share(port("sheen_roughness")),
            film = Share(port("iridescence")),
            film_thickness = port("iridescence_thickness").X / GltfAsset.NanometersPerMicrometer,
            film_index = port("iridescence_ior").X,
            retroreflection = port("retroreflection").X,
            emission = port("emissive").AsVector3() * port("emissive_strength").X,
        }, start, coated);
        return transmission > 0f && thickness <= 0f ? raised with { surface = raised.surface with { thin_wall = 1f } } : raised;
    }

    private static material_texel SpecularGlossiness(material_texel start, Func<string, Vector4> port, Option<metal_surface_properties> coated) {
        Vector4 mirror = port(SpecularGlossinessName);
        (Vector3 color, float metalness) = Divided(port("diffuse").AsVector3() * (1f - Largest(mirror.AsVector3())), mirror.AsVector3());
        return Gltf(start, name => name switch {
            "base_color" => new Vector4(color, 1f),
            "metallic" => new Vector4(metalness),
            "roughness" => new Vector4(1f - mirror.W),
            "ior" => Vector4.Zero,
            "specular_color" => metalness > 0f ? new Vector4(UsualReflectance) : mirror,
            _ => port(name),
        }, coated);
    }

    // --- [PREVIEW_SURFACE]

    private static material_texel Preview(material_texel start, Func<string, Vector4> port, Option<metal_surface_properties> coated) {
        bool split = port("useSpecularWorkflow").X > 0f;
        (Vector3 seen, Vector3 mirrored, float index) = (port("diffuseColor").AsVector3(), port("specularColor").AsVector3(), float.Max(port("ior").X, 1f));
        (Vector3 color, float metalness) = split ? Divided(seen, mirrored) : (seen, Share(port("metallic")));
        (float presence, float clear) = (Share(port("opacity")), port("opacityThreshold").X, port("opacityMode").X) switch {
            (var held, > 0f and var least, _) => (held >= least ? 1f : 0f, 0f),
            (var held, _, > 0f) => (held, 0f),
            (var held, _, _) => (1f, 1f - held),
        };
        Vector2 slope = SlopeOf(port("normal"));
        material_texel raised = Raised(new material_exchange {
            body = color,
            metal = color,
            metalness = metalness,
            index = index,
            reflectance = split && metalness <= 0f ? mirrored : new Vector3(surface_index_reflect(index)),
            opacity = presence,
            roughness = Share(port("roughness")),
            slope = slope,
            coat_slope = slope,
            visibility = Share(port("occlusion")),
            coat = Share(port("clearcoat")),
            coat_index = index,
            coat_roughness = Share(port("clearcoatRoughness")),
            sheen_roughness = surface_fuzz_sheen(start.surface.fuzz_roughness),
            film_index = start.surface.film_ior,
            emission = port("emissiveColor").AsVector3(),
            height = port("displacement").X,
        }, start, coated);
        return raised with { surface = raised.surface with { transmission = Vector128.Create(1f, 1f, 1f, clear) } };
    }

    internal static (Vector3 Color, float Metalness) Divided(Vector3 diffuse, Vector3 specular) {
        (float light, float facing) = (Largest(diffuse), Largest(specular));
        float linear = light + facing - (2f * UsualReflectance);
        float metalness = facing <= UsualReflectance ? 0f
            : float.Clamp((float.Sqrt((linear * linear) - (4f * UsualReflectance * (UsualReflectance - facing))) - linear) / (2f * UsualReflectance), 0f, 1f);
        Vector3 body = metalness < 1f ? diffuse / (1f - metalness) : specular;
        Vector3 metal = metalness > 0f ? (specular - new Vector3(UsualReflectance * (1f - metalness))) / metalness : body;
        return (Vector3.Clamp(Vector3.Lerp(body, metal, metalness), Vector3.Zero, Vector3.One), metalness);
    }

    // --- [ONE_HIGHLIGHT]

    internal static Option<metal_surface_properties> Coated(MaterialValues stated)
        => Some(stated.Texel.surface).Filter(_ => stated.Includes(material_property.coat_ior) && stated.Includes(material_property.coat_darkening) && material_property.coat.Lanes.Take(3).All(stated.Lanes.Contains));

    private static material_texel Raised(material_exchange seen, material_texel start, Option<metal_surface_properties> coated) {
        (Vector3 tint, float index, float darkening) = coated.Map(static finish => (finish.coat.AsVector3(), finish.coat_ior, finish.coat_darkening)).IfNone((Vector3.One, seen.coat_index, 0f));
        float cover = coated.Map(finish => seen.coat switch {
            _ when float.Abs(surface_coat_cover(finish.coat[3], index, seen.coat_index) - seen.coat) < 1e-3f => finish.coat[3],
            >= 1f => 1f,
            var part => surface_coat_cover(part, seen.coat_index, index),
        }).IfNone(seen.coat);
        float trapped = surface_coat_trap(index);
        Vector3 shown = seen.Color;
        Vector3 bare = Vector3.Min(cover is 0f || (darkening is 0f && tint == Vector3.One) ? shown : new Vector3(Beneath(shown.X, tint.X), Beneath(shown.Y, tint.Y), Beneath(shown.Z, tint.Z)), Vector3.One);
        Vector3 filter = Vector3.Max(Vector3.Lerp(Vector3.One, tint, cover), new Vector3(1e-6f));
        float facing = surface_index_reflect(coated.IsSome ? surface_index_cover(seen.index, cover, index) : seen.index);
        Vector3 specular = new(Mirrored(seen.reflectance.X, shown.X, bare.X), Mirrored(seen.reflectance.Y, shown.Y, bare.Y), Mirrored(seen.reflectance.Z, shown.Z, bare.Z));
        float strongest = Largest(specular);
        float roughness = surface_roughness_gather(seen.roughness, cover, seen.coat_roughness);
        Vector2 stretch = material_exchange_leaning(seen.stretch * Fourth(seen.roughness), Fourth(roughness));
        Vector3 emitted = seen.emission / filter;
        float light = Largest(emitted);
        bool sheet = seen.passed > 0f;
        return start with {
            surface = material_texel.Unformed.surface with {
                @base = new Vector4(bare, 1f).AsVector128(),
                conductor = new Vector4(bare, seen.metalness).AsVector128(),
                specular = Tinted(specular, strongest),
                roughness = roughness,
                ior = float.Min(coated.IsNone && strongest > 1f ? surface_reflectance_index(facing * strongest) : seen.index, material_property.specular_ior.Channel.Most),
                anisotropy = Vector64.Create(stretch.X, stretch.Y),
                retroreflection = seen.retroreflection,
                opacity = seen.opacity,
                transmission = new Vector4(Vector3.Min(seen is { transmission: > 0f, depth: <= 0f } ? bare : seen.attenuation, Vector3.One), seen.transmission).AsVector128(),
                transmission_depth = seen.depth,
                dispersion = float.Min(seen.dispersion, material_property.dispersion.Channel.Most),
                thickness = seen.thickness,
                thin_wall = sheet ? 1f : 0f,
                subsurface = new Vector4(sheet ? Vector3.Min(seen.passing / filter, Vector3.One) : Vector3.One, seen.passed).AsVector128(),
                subsurface_radius = material_texel.Unformed.surface.subsurface_radius.WithElement(3, sheet ? 1f : 0f),
                coat = new Vector4(tint, cover).AsVector128(),
                coat_roughness = seen.coat_roughness,
                coat_ior = index,
                coat_darkening = darkening,
                fuzz = Tinted(seen.sheen, Largest(seen.sheen)),
                fuzz_roughness = surface_sheen_fuzz(seen.sheen_roughness),
                film_weight = seen.film,
                film_thickness = seen.film_thickness,
                film_ior = seen.film_index,
                emission = new Vector4(light > 0f ? emitted / light : Vector3.One, light).AsVector128(),
            },
            slope = seen.slope,
            coat_slope = seen.coat_slope,
            visibility = seen.visibility,
            height = seen.height,
            coat_height = seen.height,
        };

        float Beneath(float light, float through) => surface_coat_unveil(light, through, cover, darkening, trapped);

        float Mirrored(float reflectance, float veiled, float beneath) => Ratio(reflectance, Ratio(veiled, beneath) * facing);

        static float Ratio(float part, float whole) => whole > 0f ? part / whole : 1f;

        static Vector128<float> Tinted(Vector3 color, float strongest) => new Vector4(strongest > 0f ? color / strongest : Vector3.One, float.Min(strongest, 1f)).AsVector128();

        static float Fourth(float value) => value * value * (value * value);
    }

    // --- [MIXED]

    internal static material_texel Mixed(material_texel under, material_texel over, float share) {
        (metal_surface_properties a, metal_surface_properties b) = (under.surface, over.surface);
        (float body, float metal) = (Part(1f - a.conductor[3], 1f - b.conductor[3]), Part(a.conductor[3], b.conductor[3]));
        bool parted = a.roughness != b.roughness || a.anisotropy != b.anisotropy;
        (metal_surface_properties narrow, metal_surface_properties wide, float broad) = a.roughness <= b.roughness ? (a, b, share) : (b, a, 1f - share);
        Vector3 taken = Reflected(wide) * broad;
        Vector3 whole = Vector3.Max(taken + (Reflected(narrow) * (1f - broad)), new Vector3(1e-9f));
        Vector3 haze = taken / whole;
        float strongest = Largest(haze);
        return under with {
            surface = a with {
                @base = Between(a.@base, b.@base, body),
                conductor = Between(a.conductor, b.conductor, metal).WithElement(3, float.Lerp(a.conductor[3], b.conductor[3], share)),
                edge = Vector3.Lerp(a.edge, b.edge, metal),
                conductor_weight = float.Lerp(a.conductor_weight, b.conductor_weight, metal),
                diffuse_roughness = float.Lerp(a.diffuse_roughness, b.diffuse_roughness, body),
                specular = Between(narrow.specular, parted ? narrow.specular : wide.specular, a.roughness <= b.roughness ? body : 1f - body),
                ior = float.Lerp(a.ior, b.ior, body),
                roughness = narrow.roughness,
                anisotropy = narrow.anisotropy,
                haze = parted ? new Vector4(strongest > 0f ? haze / strongest : Vector3.One, strongest).AsVector128() : Between(a.haze, b.haze, share),
                haze_roughness = parted ? wide.roughness : float.Lerp(a.haze_roughness, b.haze_roughness, share),
                haze_anisotropy = parted ? wide.anisotropy : a.haze_anisotropy + (share * (b.haze_anisotropy - a.haze_anisotropy)),
                transmission = Between(a.transmission, b.transmission, body),
                transmission_depth = float.Lerp(a.transmission_depth, b.transmission_depth, body),
                scattering = Between(a.scattering, b.scattering, body),
                dispersion = float.Lerp(a.dispersion, b.dispersion, body),
                thin_wall = float.Lerp(a.thin_wall, b.thin_wall, share),
                subsurface = Between(a.subsurface, b.subsurface, body),
                subsurface_radius = Between(a.subsurface_radius, b.subsurface_radius, body),
                coat = Between(a.coat, b.coat, share),
                coat_roughness = float.Lerp(a.coat_roughness, b.coat_roughness, share),
                coat_ior = float.Lerp(a.coat_ior, b.coat_ior, share),
                coat_darkening = float.Lerp(a.coat_darkening, b.coat_darkening, share),
                fuzz = Between(a.fuzz, b.fuzz, share),
                fuzz_roughness = float.Lerp(a.fuzz_roughness, b.fuzz_roughness, share),
                film_weight = float.Lerp(a.film_weight, b.film_weight, share),
                film_thickness = float.Lerp(a.film_thickness, b.film_thickness, share),
                film_ior = float.Lerp(a.film_ior, b.film_ior, share),
                emission = Between(a.emission, b.emission, share),
                opacity = float.Lerp(a.opacity, b.opacity, share),
            },
            slope = Vector2.Lerp(under.slope, over.slope, share),
            coat_slope = Vector2.Lerp(under.coat_slope, over.coat_slope, share),
        };

        float Part(float first, float second) => ((first * (1f - share)) + (second * share)) switch { > 0f and var both => second * share / both, _ => share };

        static Vector128<float> Between(Vector128<float> first, Vector128<float> second, float at) => first + (at * (second - first));

        static Vector3 Reflected(metal_surface_properties surface)
            => Vector3.Lerp(surface.specular.AsVector3() * (surface.specular[3] * surface_index_reflect(surface.ior)), surface.conductor.AsVector3() * surface.conductor_weight, surface.conductor[3]);
    }

    // --- [ARITHMETIC]

    internal static float Largest(Vector3 color) => float.Max(color.X, float.Max(color.Y, color.Z));

    private static Vector2 SlopeOf(Vector4 normal) => new Vector2(-normal.X, normal.Y) / float.Max(normal.Z, 1e-3f);

    private static Vector3 Unit(Vector4 value) => value.AsVector3() is var held && held.Length() is > 0f and var length ? held / length : Vector3.Zero;

    private static Vector4 Weighted(Vector4 color, Vector4 weight) => Vector4.Clamp(new Vector4(color.AsVector3(), weight.X), Vector4.Zero, Vector4.One);

    private static float Share(Vector4 value) => float.Clamp(value.X, 0f, 1f);
}
