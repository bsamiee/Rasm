#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/relief.h"
#include "../structure/solids.h"
#include "../structure/strands.h"
#include "../weathering/fronts.h"

// --- [VALUES] --------------------------------------------------------------------------

typedef enum material_glass_constituent : uint32_t { material_glass_constituent_wire = material_solid_constituents, material_glass_constituent_coating, material_glass_constituent_backing, material_glass_constituents } material_glass_constituent;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_spin {
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place the disc was spun about");
    float ring PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of a ring");
    float ring_pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance to the next ring, 0 for a sheet that was never spun");
    float wobble PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Deviation of a ring from a circle");
    float bullion PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Glass left standing at the center");
    float bullion_radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius over which it thins out");
    float punty PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the scar where the rod broke off");
    float punty_radius PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Radius of that scar");
    uint32_t seed MEANING("Draw of the disc");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at) const -> Dual<2>;
#endif
} material_spin;

typedef struct material_ribs {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between threads of glass that run down the face, 0 for none") USUAL(0.01F, 0.1F);
    float width PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Half the width of a thread at a third of its height") USUAL(0.0005F, 0.004F);
    float height PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Rise of a thread above the face, a groove below 0") USUAL(0.0002F, 0.002F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction from one thread to the next");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Deviation of a thread from its line") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Length over which it strays") USUAL(0.02F, 0.2F);
    float drop PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the drops that hang on a thread, 0 for none") USUAL(0.001F, 0.01F);
    float drop_height PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Rise of a drop above the face") USUAL(0.0003F, 0.003F);
    float drop_spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between drops of one thread") USUAL(0.02F, 0.2F);
    uint32_t seed MEANING("Draw of the threads");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at) const -> Dual<2>;
#endif
} material_ribs;

typedef struct ROLE(finish, 0.2F) material_wires {
    packed_float3 color COLOR("Reflectance of the metal head-on, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the metal");
    packed_float2 spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between wires across and down, 0 for none") USUAL(0.0F, 0.025F);
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Diameter of a wire") USUAL(0.0004F, 0.001F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the mesh in the sheet");
    float anisotropy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stretch of a highlight across the round of a wire");
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the mesh over the thickness");
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance the rollers dragged a wire from its line");
    uint32_t seed MEANING("Draw of the mesh");
    STAGE
} material_wires;

typedef struct ROLE(finish, 0.5F) material_glass_coating {
    packed_float3 color COLOR("Color of an enamel or reflectance of a metal, linear Rec.709");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light it stops, 0 for a clear film");
    packed_float3 spoiled COLOR("The same once air and water reached it");
    float spoiled_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Its roughness then");
    packed_float3 backing COLOR("Color behind it, seen where it came away");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Enamel at 0, metal at 1");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the sound coating");
    float behind PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 on the near face, 1 seen through the sheet");
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Thickness of the coating") USUAL(0.05F, 60.0F);
    float ior PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Index of a clear film thin enough to interfere, 0 for a coating that is none");
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between dots across and down, 0 for a whole face") USUAL(0.0F, 0.01F);
    packed_float2 diameter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Diameter of a dot where the grade starts and where it ends");
    packed_float2 grade PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Places down the sheet where the grade starts and ends");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of every other row over the pitch");
    float age PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Years since it was laid");
    float halo PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the spoiled rim around a loss");
    material_fronts losses MEANING("Where it comes away, by year");
    STAGE
} material_glass_coating;

typedef struct ROLE(substance, 0.5F) material_glass {
    material_solid sheet;
    material_spin spin;
    material_ribs ribs MEANING("Threads and drops laid on the near face");
    material_wires wires;
    material_glass_coating coating;
    uint32_t pane PARAMETER(parameter_unit_one, 0, 1, "A body whose far face the model holds at 0, a pane modelled as one face seen from both sides at 1");
    STAGE
} material_glass;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_spin::operator()(const Surface_location at) const -> Dual<2> {
    const auto turned = [&] {
        const Dual<2> radius = length(plane_axis(at, float2(1.0F, 0.0F)) - center.x, plane_axis(at, float2(0.0F, 1.0F)) - center.y);
        const Dual<2> strayed = radius + (wobble > 0.0F ? unit_fields(at, bullion_radius + ring_pitch, 1.0F, branch(seed, 1U))[0] * wobble : Dual<2>(0.0F));
        const Dual<2> waved = gradient_noise(seed)(Place<1, 2, true>{{{{strayed * (1.0F / ring_pitch), 0.0F}}}, metal::float2x2(1.0F), int2(0), 0U, 0U});
        const Dual<2> fall = radius * safe_div(1.0F, bullion_radius);
        return waved * ring + exp(-(fall * fall)) * bullion + coverage(strayed - punty_radius) * punty;
    };
    return ring_pitch > 0.0F ? turned() : Dual<2>(0.0F);
}

inline auto material_ribs::operator()(const Surface_location at) const -> Dual<2> {
    const auto spun = [&] {
        const float pixel = at.footprint();
        const Strand_guide path = straight_guide(at, direction);
        const float line = metal::floor(path.along.value / spacing);
        const uint thread = pcg(uint3(as_type<uint>(int(line)), seed, 1U)).x;
        const Surface_location own{float3(path.across.value, 0.0F, 0.0F), float3(path.across.slope.x, 0.0F, 0.0F), float3(path.across.slope.y, 0.0F, 0.0F)};
        const Dual<2> strayed = wander > 0.0F ? undulation(own, float3(reach), thread) * wander : Dual<2>(0.0F);
        const Dual<2> beside = path.along - (line + 0.5F) * spacing + strayed;
        const auto hung = [&] {
            const Dual<2> run = path.across * (1.0F / drop_spacing) + unit_draws(uint2(thread)).x;
            const float place = metal::floor(run.value);
            const float2 draw = unit_draws(pcg(uint3(as_type<uint>(int(place)), thread, 2U))).xy;
            const float room = 1.0F - metal::min(2.0F * drop / drop_spacing, 1.0F);
            const Dual<2> from = (run - place - 0.5F - room * (draw.x - 0.5F)) * drop_spacing;
            return mound<2>(length(from, beside), drop * (0.5F + 0.5F * draw.y), pixel) * drop_height;
        };
        const Dual<2> thread_rise = mound(beside, width, pixel) * height;
        return drop > 0.0F ? max(thread_rise, hung()) : thread_rise;
    };
    return spacing > 0.0F ? spun() : Dual<2>(0.0F);
}

inline auto material_wires::operator()(const Surface_state held) const -> Surface_state {
    const auto meshed = [&] {
        const float2 mesh(spacing);
        const Dual<2> bent = swelled(held.stock, 0.0F, material_swell{.height = stray, .width = 4.0F * metal::max(mesh.x, mesh.y)}, leveled_melt, seed);
        const auto strand = [&](const float angle, const float gap) {
            const Dual<2> place = plane_axis(held.stock, bearing(turn + angle)) + bent;
            const Dual<2> away = place - metal::rint(place.value / gap) * gap;
            return gap > 0.0F ? mix(Dual<2>(diameter / gap), coverage(away - 0.5F * diameter) - coverage(away + 0.5F * diameter), noise_visibility(held.stock.footprint() / gap)) : Dual<2>(0.0F);
        };
        const Dual<2> upright = strand(0.0F, mesh.x);
        const Dual<2> level = strand(M_PI_2_F, mesh.y);
        const float2 stretched = slope_moment(anisotropy, turn + M_PI_2_F * float(upright.value < level.value));
        const auto wire = with<&metal_surface_properties::anisotropy>(metallic_beneath(held.surface, float3(color), roughness, depth), stretched);
        return held.replaced(wire, upright + level - upright * level, material_glass_constituent_wire);
    };
    return diameter > 0.0F && metal::any(float2(spacing) > 0.0F) ? meshed() : held;
}

inline auto material_glass_coating::operator()(const Surface_state held) const -> Surface_state {
    const auto dotted = [&] {
        const Dual<2> across = plane_axis(held.site, float2(1.0F, 0.0F));
        const Dual<2> down = plane_axis(held.site, float2(0.0F, 1.0F));
        const Dual<2> breadth = mix(Dual<2>(diameter.x), diameter.y, saturate((down - grade.x) * safe_div(1.0F, grade.y - grade.x)));
        const Dual<2> center = fold(Steps<2U>(), Dual<2>(INFINITY), [&](const uint index, const Dual<2> nearest) {
            const float row = metal::floor(down.value / pitch.y - 0.5F) + float(index);
            const Dual<2> beside = across - pitch.x * (0.5F + stagger * (row - 2.0F * metal::floor(0.5F * row)));
            return min(nearest, length(beside - pitch.x * metal::rint(beside.value / pitch.x), down - pitch.y * (row + 0.5F)));
        });
        const Dual<2> mean = saturate(breadth * breadth * (M_PI_4_F / (pitch.x * pitch.y)));
        return mix(mean, coverage(center - breadth * 0.5F), noise_visibility(held.site.footprint() / metal::min(pitch.x, pitch.y)));
    };
    const auto laid = [&] {
        const Dual<2> printed = pitch.x > 0.0F && pitch.y > 0.0F ? dotted() : Dual<2>(1.0F);
        const float covered = printed.value;
        const Dual<2> depth = age > 0.0F ? losses(held, age).depth : Dual<2>(-INFINITY);
        const float gone = coverage(-depth).value;
        const float bitten = age > 0.0F ? 1.0F - smootherstep(0.0F, halo, -depth.value) : 0.0F;
        const float3 seen = metal::mix(float3(color), float3(spoiled), bitten);
        const float worn = metal::mix(roughness, spoiled_roughness, bitten);
        const float3 passed = absorbed(medium_in(held.surface), 2.0F * behind * held.surface.thickness).rgb;
        const auto filmed = with<&metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(held.surface, 1.0F, thickness, ior);
        const auto enamel = matte(beneath(held.surface, seen * passed), metal::mix(worn, held.surface.roughness, behind));
        const auto stopped = phase_mixed(enamel, metallic_beneath(held.surface, seen, worn, behind), metalness);
        constexpr float micrometer = 1.0e-6F;
        return (ior > 0.0F ? held.replaced(filmed, covered * (1.0F - gone), held.constituent) : held)
            .replaced(stopped, opacity * covered, material_glass_constituent_coating)
            .replaced(beneath(held.surface, float3(backing) * passed), opacity * covered * gone, material_glass_constituent_backing)
            .with<&Surface_state::oxide>(metal::max(held.oxide, bitten * covered))
            .raised(printed * (thickness * micrometer * (1.0F - behind) * (1.0F - gone)));
    };
    return opacity > 0.0F || ior > 0.0F ? laid() : held;
}

static inline auto paned(const metal_surface_properties sheet) -> metal_surface_properties {
    return with<&metal_surface_properties::transmission, &metal_surface_properties::transmission_depth, &metal_surface_properties::scattering, &metal_surface_properties::thin_wall>(
        sheet, float4(absorbed(medium_in(sheet), sheet.thickness).rgb, sheet.transmission.a), 0.0F, float4(0.0F), 1.0F);
}

inline auto material_glass::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state made = grown_over(held >> sheet, spin(held.site) + ribs(held.site)) >> wires >> coating;
    return pane > 0U ? made.with<&Surface_state::surface>(paned(made.surface)) : made;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_wires material_wires_georgian = {.color = {0.56F, 0.54F, 0.52F}, .roughness = 0.32F, .spacing = {0.0127F, 0.0127F}, .diameter = 4.8e-4F, .anisotropy = 0.6F, .depth = 0.5F, .stray = 0.0012F};

PRESET material_glass_coating material_glass_coating_silver = {.color = {0.955F, 0.945F, 0.91F}, .opacity = 1.0F, .metalness = 1.0F, .roughness = 0.02F, .behind = 1.0F};
PRESET material_glass_coating material_glass_coating_two_way = {.color = {0.93F, 0.93F, 0.92F}, .opacity = 0.6F, .metalness = 1.0F, .roughness = 0.02F, .behind = 1.0F};
PRESET material_glass_coating material_glass_coating_old_silver = {
    .color = {0.90F, 0.87F, 0.80F}, .opacity = 1.0F, .spoiled = {0.35F, 0.24F, 0.13F}, .spoiled_roughness = 0.32F, .backing = {0.045F, 0.035F, 0.03F}, .metalness = 1.0F, .roughness = 0.03F, .behind = 1.0F, .age = 110.0F, .halo = 0.004F,
    .losses = {.preference = {.seam = 4.0F, .reach = 0.02F, .clustering = 1.4F, .cluster = 0.12F}, .sites = {.spacing = 0.02F, .delay = 260.0F, .speed = 9.0e-5F, .speed_spread = 2.0F, .raggedness = 0.7F, .generations = 2U}, .grain = 0.012F}
};
PRESET material_glass_coating material_glass_coating_frit = {.color = {0.82F, 0.83F, 0.81F}, .opacity = 0.96F, .roughness = 0.45F, .thickness = 30.0F, .pitch = {0.008F, 0.0069282F}, .diameter = {0.0095F, 0.0012F}, .grade = {0.03F, 0.28F}, .stagger = 0.5F};
PRESET material_glass_coating material_glass_coating_windshield_band = {.color = {0.012F, 0.012F, 0.013F}, .opacity = 1.0F, .roughness = 0.4F, .behind = 1.0F, .thickness = 20.0F, .pitch = {0.003F, 0.0025981F}, .diameter = {0.0036F, 4.0e-4F}, .grade = {0.02F, 0.06F}, .stagger = 0.5F};
PRESET material_glass_coating material_glass_coating_dichroic = {.thickness = 0.34F, .ior = 2.35F};

PRESET material_glass material_glass_float = {.sheet = {.matrix = material_medium_clear_glass, .faces = {material_face_floated, material_face_floated}, .thickness = 0.006F}};
PRESET material_glass material_glass_low_iron = {.sheet = {.matrix = material_medium_low_iron_glass, .faces = {material_face_floated, material_face_floated}, .thickness = 0.01F}};
PRESET material_glass material_glass_bronze = {.sheet = {.matrix = material_medium_bronze_glass, .faces = {material_face_floated, material_face_floated}, .thickness = 0.006F}};
PRESET material_glass material_glass_reeded = {.sheet = {.matrix = material_medium_clear_glass, .faces = {material_face_reeded, material_face_rolled}, .thickness = 0.004F}};
PRESET material_glass material_glass_fluted = {.sheet = {.matrix = material_medium_low_iron_glass, .faces = {material_face_fluted, material_face_rolled}, .thickness = 0.008F}};
PRESET material_glass material_glass_hammered = {.sheet = {.matrix = material_medium_clear_glass, .faces = {material_face_hammered, material_face_rolled}, .thickness = 0.004F}};
PRESET material_glass material_glass_rain = {.sheet = {.matrix = material_medium_clear_glass, .faces = {material_face_rain, material_face_rolled}, .thickness = 0.004F}};
PRESET material_glass material_glass_cathedral = {.sheet = {.matrix = {.absorption = {95.0F, 22.0F, 48.0F}, .ior = 1.5234F, .dispersion = 0.0156F}, .inclusions = {material_inclusions_drawn_seeds}, .faces = {material_face_wavy, material_face_rolled}, .cords = {.height = 3.0e-5F, .width = 0.004F}, .thickness = 0.003F}};
PRESET material_glass material_glass_bubbled = {.sheet = {.matrix = material_medium_low_iron_glass, .inclusions = {material_inclusions_seeds}, .faces = {material_face_wavy, material_face_wavy}, .thickness = 0.008F}};
PRESET material_glass material_glass_crackle = {.sheet = {.matrix = material_medium_clear_glass, .clefts = {material_clefts_quenched}, .faces = {material_face_wavy, material_face_wavy}, .thickness = 0.006F}};
PRESET material_glass material_glass_wired = {.sheet = {.matrix = material_medium_clear_glass, .faces = {material_face_rolled, material_face_rolled}, .thickness = 0.006F}, .wires = material_wires_georgian};
PRESET material_glass material_glass_laminated = {.sheet = {.matrix = material_medium_clear_glass, .zoning = {.second = {.absorption = {2.0F, 2.0F, 4.0F}, .scattering = {3.3F, 3.3F, 3.3F}, .ior = 1.485F, .dispersion = 0.0156F}, .share = 0.119F}, .faces = {material_face_floated, material_face_floated}, .thickness = 0.0135F}};
PRESET material_glass material_glass_laminated_opal = {.sheet = {.matrix = material_medium_clear_glass, .zoning = {.second = {.absorption = {2.0F, 2.0F, 4.0F}, .scattering = {380.0F, 380.0F, 380.0F}, .ior = 1.485F, .dispersion = 0.0156F}, .share = 0.119F}, .faces = {material_face_floated, material_face_floated}, .thickness = 0.0135F}};
PRESET material_glass material_glass_acid_etched = {.sheet = {.matrix = material_medium_low_iron_glass, .faces = {material_face_acid_etched, material_face_floated}, .thickness = 0.006F}};
PRESET material_glass material_glass_sandblasted = {.sheet = {.matrix = material_medium_clear_glass, .faces = {material_face_sandblasted, material_face_floated}, .thickness = 0.006F}};
PRESET material_glass material_glass_frit = {.sheet = {.matrix = material_medium_low_iron_glass, .faces = {material_face_floated, material_face_floated}, .thickness = 0.008F}, .coating = material_glass_coating_frit};
PRESET material_glass material_glass_dichroic = {.sheet = {.matrix = material_medium_low_iron_glass, .faces = {material_face_floated, material_face_floated}, .thickness = 0.006F}, .coating = material_glass_coating_dichroic};
PRESET material_glass material_glass_mirror = {.sheet = {.matrix = material_medium_low_iron_glass, .faces = {material_face_floated, material_face_floated}, .thickness = 0.004F}, .coating = material_glass_coating_silver};
PRESET material_glass material_glass_mirror_aged = {.sheet = {.matrix = material_medium_clear_glass, .faces = {material_face_floated, material_face_rolled}, .thickness = 0.004F}, .coating = material_glass_coating_old_silver};
PRESET material_glass material_glass_crown = {
    .sheet = {.matrix = {.absorption = {48.0F, 16.0F, 26.0F}, .ior = 1.5234F, .dispersion = 0.0156F}, .inclusions = {material_inclusions_drawn_seeds}, .faces = {material_face_rolled, material_face_rolled}, .thickness = 0.0025F},
    .spin = {.center = {0.15F, 0.15F}, .ring = 3.0e-4F, .ring_pitch = 0.014F, .wobble = 0.0014F, .bullion = 0.009F, .bullion_radius = 0.045F, .punty = 0.0025F, .punty_radius = 0.014F}
};
PRESET material_glass material_glass_cast = {.sheet = {.matrix = {.absorption = {32.0F, 9.0F, 13.0F}, .ior = 1.5234F, .dispersion = 0.0156F}, .inclusions = {material_inclusions_seeds, material_inclusions_stones}, .faces = {material_face_cast, material_face_wavy}, .cords = {.height = 1.0e-4F, .width = 0.012F}, .thickness = 0.022F}};
