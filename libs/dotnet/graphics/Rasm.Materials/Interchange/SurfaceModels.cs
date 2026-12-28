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

internal sealed record SurfaceModel(
    Func<material_texel, Func<string, Vector4>, Option<shading_surface_properties>, material_texel> Raise, Seq<MaterialProperty> Always, params Seq<(string Port, Seq<MaterialProperty> Properties)> Given) {
    internal const string GltfName = "gltf_pbr";
    internal const string SpecularGlossinessName = "specular_glossiness";
    internal const string PreviewName = "UsdPreviewSurface";
    internal const string FilmThickness = "thin_film_thickness";
    internal const float GltfCoatIndex = 1.5f;
    private const float UsualReflectance = 0.04f;

    private static readonly Seq<MaterialProperty> s_coat = [
        MaterialProperty.Coat, MaterialProperty.CoatRoughness, MaterialProperty.CoatIor, MaterialProperty.CoatDarkening, MaterialProperty.CoatSlope,
    ];
    private static readonly Seq<MaterialProperty> s_seen = [
        MaterialProperty.Base, MaterialProperty.Conductor, MaterialProperty.Specular, MaterialProperty.SpecularRoughness, MaterialProperty.SpecularIor, MaterialProperty.GeometryOpacity,
        MaterialProperty.Slope, MaterialProperty.Visibility,
    ];
    private static readonly Seq<MaterialChannel> s_ports = material_texel.Stored.Filter(static channel => !channel.Inputs.IsEmpty).Strict();
    private static readonly SurfaceModel s_openPbr = new(static (start, port, _) => OpenPbr(start, port), FidelityTable.OpenPbr.Own.Filter(static property => property is not (
        MaterialProperty.Height or MaterialProperty.CoatHeight or MaterialProperty.Haze or MaterialProperty.HazeRoughness or MaterialProperty.HazeAnisotropy or MaterialProperty.HazeWithin or
        MaterialProperty.Fluorescence or MaterialProperty.FluorescenceBand)).Strict());
    private static readonly SurfaceModel s_gltf = new(Gltf, s_seen,
        ("anisotropy_strength", [MaterialProperty.Anisotropy]), ("emissive", [MaterialProperty.Emission]), ("retroreflection", [MaterialProperty.Retroreflection]), ("clearcoat", s_coat),
        ("transmission", [MaterialProperty.Transmission, MaterialProperty.TransmissionDepth, MaterialProperty.Dispersion, MaterialProperty.Thickness, MaterialProperty.GeometryThinWalled]),
        ("diffuse_transmission", [MaterialProperty.Subsurface, MaterialProperty.SubsurfaceScatterAnisotropy, MaterialProperty.GeometryThinWalled]),
        ("sheen_color", [MaterialProperty.Fuzz, MaterialProperty.FuzzRoughness]),
        ("iridescence", [MaterialProperty.ThinFilmWeight, MaterialProperty.ThinFilmThickness, MaterialProperty.ThinFilmIor]));

    private static readonly FrozenDictionary<string, string> s_standard = FormatListing.Current.Models["standard_surface"].ToFrozenDictionary(StringComparer.Ordinal);

    internal static FrozenDictionary<string, SurfaceModel> Listed { get; } = new Dictionary<string, SurfaceModel>(StringComparer.Ordinal) {
        ["open_pbr_surface"] = s_openPbr,
        ["standard_surface"] = s_openPbr with {
            Raise = static (start, port, _) => OpenPbr(start, name => name switch {
                "specular_roughness" => Widened(port("specular_roughness").X, port("specular_anisotropy").X),
                "transmission_dispersion_scale" => new Vector4(port("transmission_dispersion").X > 0f ? 1f : 0f),
                "fuzz_roughness" => new Vector4(shading_surface_sheen_fuzz(Share(port("sheen_roughness")))),
                "coat_roughness" => Widened(port("coat_roughness").X, port("coat_anisotropy").X),
                "coat_darkening" => Vector4.Zero,
                "thin_film_weight" => new Vector4(port(FilmThickness).X > 0f ? 1f : 0f),
                FilmThickness => port(FilmThickness) / 1000f,
                "geometry_opacity" => new Vector4(Vector3.Dot(port("opacity").AsVector3(), new Vector3(1f / 3f))),
                "geometry_tangent" => Turned(port("tangent"), port("normal"), port("specular_rotation").X),
                "geometry_coat_tangent" => Turned(port("tangent"), port("coat_normal"), port("coat_rotation").X),
                _ => port(s_standard.GetValueOrDefault(name, name)),
            }),
        },
        [GltfName] = s_gltf,
        [SpecularGlossinessName] = s_gltf with { Raise = SpecularGlossiness },
        [PreviewName] = new(Preview, s_seen.Add(MaterialProperty.Transmission), ("clearcoat", s_coat), ("displacement", [MaterialProperty.Height]), ("emissiveColor", [MaterialProperty.Emission])),
    }.ToFrozenDictionary(StringComparer.Ordinal);

    internal Seq<MaterialProperty> Stated(Func<string, bool> gives) => Always + Given.Filter(row => gives(row.Port)).Bind(static row => row.Properties);

    // --- [OPEN_PBR]

    private static material_texel OpenPbr(material_texel start, Func<string, Vector4> port) {
        material_texel read = s_ports.Fold(start, (held, channel) => held.With(channel.Property, Vector4.Clamp(
            channel.Inputs.At(1).Fold(port(channel.Inputs[0]), (color, weight) => color with { W = port(weight).X }), new Vector4(channel.Least), new Vector4(channel.Most))));
        shading_surface_properties own = read.surface;
        (float metal, float depth, float abbe) = (Share(port("base_metalness")), own.transmission_depth, port("transmission_dispersion_abbe_number").X);
        (Vector4 normal, Vector4 outer) = (port("geometry_normal"), port("geometry_coat_normal"));
        Vector3 optical = MaterialX.Each(Vector3.Max(own.transmission.AsVector3(), new Vector3(float.ScaleB(1f, -126))), static lane => -float.Log(lane));
        Vector3 scattered = port("transmission_scatter").AsVector3();
        Vector3 reflecting = Vector3.Clamp(port("base_color").AsVector3() * port("base_weight").X, Vector3.Zero, new Vector3(1.1f));
        return read with {
            surface = own with {
                conductor = new Vector4(metal > 0f ? reflecting : Vector3.One, metal).AsVector128(),
                edge = metal > 0f ? own.specular.AsVector3() : Vector3.One,
                conductor_weight = metal > 0f ? own.specular[3] : 1f,
                anisotropy = Stretched(port("specular_roughness_anisotropy"), port("geometry_tangent"), normal),
                scattering = new Vector4(depth > 0f ? new Vector3(Part(scattered.X, optical.X), Part(scattered.Y, optical.Y), Part(scattered.Z, optical.Z)) : Vector3.Zero, own.scattering[3]).AsVector128(),
                dispersion = abbe > 0f ? float.Clamp(port("transmission_dispersion_scale").X / abbe, 0f, 0.2f) : 0f,
                subsurface_radius = new Vector4(own.subsurface_radius.AsVector3() * float.Max(port("subsurface_radius").X, 0f), own.subsurface_radius[3]).AsVector128(),
                coat_anisotropy = Stretched(port("coat_roughness_anisotropy"), port("geometry_coat_tangent"), outer),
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
        return shading_surface_properties.SlopeMoment(Share(strength), Angle.FromRadians(-turn));
    }

    // --- [STANDARD_SURFACE]

    private static Vector4 Widened(float roughness, float anisotropy) {
        float narrowing = 1f - float.Clamp(anisotropy, 0f, 0.98f);
        return new Vector4(roughness * float.Pow(0.5f * (narrowing + (1f / narrowing)), 0.25f));
    }

    private static Vector4 Turned(Vector4 tangent, Vector4 normal, float turns)
        => new(Vector3.Transform(tangent.AsVector3(), Quaternion.CreateFromAxisAngle(Unit(normal), float.Tau * turns)), 0f);

    // --- [GLTF]

    private static material_texel Gltf(material_texel start, Func<string, Vector4> port, Option<shading_surface_properties> coated) {
        (float index, float facing) = port("ior").X is > 0f and var stated ? (float.Max(stated, 1f), shading_surface_index_reflect(float.Max(stated, 1f))) : (GltfCoatIndex, 1f);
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
            roughness = shading_surface_elongation_roughness(narrow, elongation),
            stretch = shading_surface_elongation_stretch(narrow, elongation) * new Vector2(cos, sin),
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

    private static material_texel SpecularGlossiness(material_texel start, Func<string, Vector4> port, Option<shading_surface_properties> coated) {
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

    private static material_texel Preview(material_texel start, Func<string, Vector4> port, Option<shading_surface_properties> coated) {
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
            reflectance = split && metalness <= 0f ? mirrored : new Vector3(shading_surface_index_reflect(index)),
            opacity = presence,
            roughness = Share(port("roughness")),
            slope = slope,
            coat_slope = slope,
            visibility = Share(port("occlusion")),
            coat = Share(port("clearcoat")),
            coat_index = index,
            coat_roughness = Share(port("clearcoatRoughness")),
            sheen_roughness = shading_surface_fuzz_sheen(start.surface.fuzz_roughness),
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

    internal static Option<shading_surface_properties> Coated(MaterialValues stated)
        => Some(stated.Texel.surface).Filter(_ => stated.Includes(MaterialProperty.CoatIor) && stated.Includes(MaterialProperty.CoatDarkening) && MaterialProperty.Coat.Floats.Take(3).All(stated.Lanes.Contains));

    private static material_texel Raised(material_exchange seen, material_texel start, Option<shading_surface_properties> coated) {
        (Vector3 tint, float index, float darkening) = coated.Map(static finish => (finish.coat.AsVector3(), finish.coat_ior, finish.coat_darkening)).IfNone((Vector3.One, seen.coat_index, 0f));
        float cover = coated.Map(finish => seen.coat switch {
            _ when float.Abs(shading_surface_coat_cover(finish.coat[3], index, seen.coat_index) - seen.coat) < 1e-3f => finish.coat[3],
            >= 1f => 1f,
            var part => shading_surface_coat_cover(part, seen.coat_index, index),
        }).IfNone(seen.coat);
        float trapped = shading_surface_coat_trap(index);
        Vector3 shown = Vector3.Lerp(seen.body, seen.metal, seen.metalness);
        Vector3 bare = Vector3.Min(cover is 0f || (darkening is 0f && tint == Vector3.One) ? shown : new Vector3(Beneath(shown.X, tint.X), Beneath(shown.Y, tint.Y), Beneath(shown.Z, tint.Z)), Vector3.One);
        Vector3 filter = Vector3.Max(Vector3.Lerp(Vector3.One, tint, cover), new Vector3(1e-6f));
        float facing = shading_surface_index_reflect(coated.IsSome ? shading_surface_index_cover(seen.index, cover, index) : seen.index);
        Vector3 specular = new(Mirrored(seen.reflectance.X, shown.X, bare.X), Mirrored(seen.reflectance.Y, shown.Y, bare.Y), Mirrored(seen.reflectance.Z, shown.Z, bare.Z));
        float strongest = Largest(specular);
        float roughness = shading_surface_roughness_gather(seen.roughness, cover, seen.coat_roughness);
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
                ior = float.Min(coated.IsNone && strongest > 1f ? shading_surface_reflectance_index(facing * strongest) : seen.index, MaterialProperty.SpecularIor.Channel.Most),
                anisotropy = Vector64.Create(stretch.X, stretch.Y),
                retroreflection = seen.retroreflection,
                opacity = seen.opacity,
                transmission = new Vector4(Vector3.Min(seen is { transmission: > 0f, depth: <= 0f } ? bare : seen.attenuation, Vector3.One), seen.transmission).AsVector128(),
                transmission_depth = seen.depth,
                dispersion = float.Min(seen.dispersion, MaterialProperty.Dispersion.Channel.Most),
                thickness = seen.thickness,
                thin_wall = sheet ? 1f : 0f,
                subsurface = new Vector4(sheet ? Vector3.Min(seen.passing / filter, Vector3.One) : Vector3.One, seen.passed).AsVector128(),
                subsurface_radius = material_texel.Unformed.surface.subsurface_radius.WithElement(3, sheet ? 1f : 0f),
                coat = new Vector4(tint, cover).AsVector128(),
                coat_roughness = seen.coat_roughness,
                coat_ior = index,
                coat_darkening = darkening,
                fuzz = Tinted(seen.sheen, Largest(seen.sheen)),
                fuzz_roughness = shading_surface_sheen_fuzz(seen.sheen_roughness),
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

        float Beneath(float light, float through) => shading_surface_coat_unveil(light, through, cover, darkening, trapped);

        float Mirrored(float reflectance, float veiled, float beneath) => Ratio(reflectance, Ratio(veiled, beneath) * facing);

        static float Ratio(float part, float whole) => whole > 0f ? part / whole : 1f;

        static Vector128<float> Tinted(Vector3 color, float strongest) => new Vector4(strongest > 0f ? color / strongest : Vector3.One, float.Min(strongest, 1f)).AsVector128();

        static float Fourth(float value) => value * value * (value * value);
    }

    // --- [MIXED]

    internal static material_texel Mixed(material_texel under, material_texel over, float share) {
        (shading_surface_properties a, shading_surface_properties b) = (under.surface, over.surface);
        (shading_surface_properties bodies, shading_surface_properties metals) = (Between(Part(1f - a.conductor[3], 1f - b.conductor[3])).surface, Between(Part(a.conductor[3], b.conductor[3])).surface);
        bool parted = a.roughness != b.roughness || a.anisotropy != b.anisotropy;
        (shading_surface_properties narrow, shading_surface_properties wide, float broad) = a.roughness <= b.roughness ? (a, b, share) : (b, a, 1f - share);
        Vector3 taken = Reflected(wide) * broad;
        Vector3 haze = taken / Vector3.Max(taken + (Reflected(narrow) * (1f - broad)), new Vector3(1e-9f));
        float strongest = Largest(haze);
        material_texel mixed = Between(share);
        return mixed with {
            surface = mixed.surface with {
                @base = bodies.@base,
                conductor = metals.conductor.WithElement(3, mixed.surface.conductor[3]),
                edge = metals.edge,
                conductor_weight = metals.conductor_weight,
                diffuse_roughness = bodies.diffuse_roughness,
                specular = parted ? narrow.specular : bodies.specular,
                ior = bodies.ior,
                roughness = narrow.roughness,
                anisotropy = narrow.anisotropy,
                haze = parted ? new Vector4(strongest > 0f ? haze / strongest : Vector3.One, strongest).AsVector128() : mixed.surface.haze,
                haze_roughness = parted ? wide.roughness : mixed.surface.haze_roughness,
                haze_anisotropy = parted ? wide.anisotropy : mixed.surface.haze_anisotropy,
                transmission = bodies.transmission,
                transmission_depth = bodies.transmission_depth,
                scattering = bodies.scattering,
                dispersion = bodies.dispersion,
                subsurface = bodies.subsurface,
                subsurface_radius = bodies.subsurface_radius,
            },
        };

        float Part(float first, float second) => ((first * (1f - share)) + (second * share)) switch { > 0f and var both => second * share / both, _ => share };

        material_texel Between(float at) {
            material_texel held = under;
            material_texel last = over;
            Span<float> lanes = MaterialTexels.Floats(ref held);
            ReadOnlySpan<float> next = MaterialTexels.Floats(ref last);
            for (int lane = 0; lane < lanes.Length; lane++)
                lanes[lane] += at * (next[lane] - lanes[lane]);
            return held;
        }

        static Vector3 Reflected(shading_surface_properties surface)
            => Vector3.Lerp(surface.specular.AsVector3() * (surface.specular[3] * shading_surface_index_reflect(surface.ior)), surface.conductor.AsVector3() * surface.conductor_weight, surface.conductor[3]);
    }

    // --- [ARITHMETIC]

    internal static float Largest(Vector3 color) => float.Max(color.X, float.Max(color.Y, color.Z));

    private static Vector2 SlopeOf(Vector4 normal) => new Vector2(-normal.X, normal.Y) / float.Max(normal.Z, 1e-3f);

    private static Vector3 Unit(Vector4 value) => value.AsVector3() is var held && held.Length() is > 0f and var length ? held / length : Vector3.Zero;

    private static float Share(Vector4 value) => float.Clamp(value.X, 0f, 1f);
}
