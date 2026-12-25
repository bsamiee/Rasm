#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../paper/crumpling.h"
#include "../stage.h"
#include "../structure/solids.h"
#include "../structure/strands.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_scrim {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between ribbons across and along, 0 for none") USUAL(0.001F, 0.01F);
    float width PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Breadth of a ribbon over that distance") USUAL(0.2F, 0.95F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height a ribbon shows through its skin") USUAL(0.00001F, 0.0003F);
    float crossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that height a ribbon loses where it dives below another");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at) const -> Dual<2>;
#endif
} material_scrim;

typedef struct material_strip {
    packed_float2 place PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the strip");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it runs in");
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of the strip, 0 for a sheet over the whole face") USUAL(0.012F, 0.05F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the strip, 0 for one that runs on");
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Deviation of a torn end from a straight cut") USUAL(0.0F, 0.003F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Deviation each halving of the width keeps along that end") USUAL(0.3F, 0.7F);
#ifdef __METAL_VERSION__
    auto edge(const Surface_location at, const uint seed) const -> Dual<2>;
#endif
} material_strip;

typedef struct ROLE(finish, 0.1F) material_sheeting {
    material_medium body MEANING("Plastic of the sheet");
    material_strip strip;
    material_scrim scrim MEANING("Woven ribbons between its skins");
    material_strands pulls MEANING("Fine ripples along the tension, none at a density of 0");
    material_crumpling crumpling;
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the sheet, 0 for none") USUAL(0.00001F, 0.0005F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face");
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief below that shows through a sheet pressed on it");
    float air PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face where it does not touch what it lies on") USUAL(0.0F, 0.4F);
    float pocket PARAMETER(parameter_unit_meter, 0.00001F, 1.0F, "Size of the largest pocket of that air") USUAL(0.001F, 0.03F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of the outline of a pocket each halving of that size keeps") USUAL(0.2F, 0.6F);
    uint32_t loose PARAMETER(parameter_unit_one, 0, 1, "Stuck to the surface at 0, a sheet of its own seen from both sides at 1");
    uint32_t seed MEANING("Draw of the sheet");
    STAGE
} material_sheeting;

typedef struct ROLE(finish, 0.3F) material_laminate {
    material_medium wear MEANING("Resin over the printed decor");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Thickness of that resin, 0 for none") USUAL(0.00005F, 0.0007F);
    float embossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the decor's own relief pressed into the face in register, 0 for a flat plate");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face");
    float matting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss the pressed pores of the decor lose");
    STAGE
} material_laminate;

#ifdef __METAL_VERSION__

#include "../glass/sheet.h"
#include "../weathering/liquids.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_scrim::operator()(const Surface_location at) const -> Dual<2> {
    const auto woven = [&] {
        const Dual<2> across = plane_axis(at, float2(1.0F, 0.0F)) * (1.0F / pitch.x);
        const Dual<2> along = plane_axis(at, float2(0.0F, 1.0F)) * (1.0F / pitch.y);
        const float over = 0.5F - 0.5F * metal::cospi(metal::floor(across.value) + metal::floor(along.value));
        const auto ribbon = [&](const Dual<2> place, const float gap) {
            const Dual<2> from = (place - metal::floor(place.value) - 0.5F) * gap;
            const Dual<2> fall = from * (2.0F / (width * gap));
            return sqrt(max(1.0F - fall * fall, 0.0F) + FLT_EPSILON);
        };
        const Dual<2> upright = ribbon(across, pitch.x) * (1.0F - crossing * over);
        const Dual<2> level = ribbon(along, pitch.y) * (1.0F - crossing * (1.0F - over));
        const float narrow = metal::min(pitch.x, pitch.y);
        const float seen = noise_visibility(at.footprint() / narrow);
        return max(upright, level) * (relief * seen) + at.hidden(4.0F * relief * relief / (width * narrow * narrow), seen);
    };
    return relief > 0.0F && metal::min(pitch.x, pitch.y) > 0.0F ? woven() : Dual<2>(0.0F);
}

inline auto material_strip::edge(const Surface_location at, const uint seed) const -> Dual<2> {
    const Surface_location own{at.point - float3(float2(place), 0.0F), at.dx, at.dy};
    const Strand_guide path = straight_guide(own, direction);
    const Dual<2> torn = tear > 0.0F ? ruggedness(at, float3(metal::max(width, tear)), raggedness, seed) * tear : Dual<2>(0.0F);
    const Dual<2> beside = width > 0.0F ? abs(path.across) - 0.5F * width : Dual<2>(-FLT_MAX);
    return length > 0.0F ? max(beside, abs(path.along) - 0.5F * length + torn) : beside;
}

inline auto material_sheeting::operator()(const Surface_state held) const -> Surface_state {
    const auto laid_on = [&] {
        const Surface_location at = held.site;
        const Dual<2> edge = strip.edge(at, branch(seed, 1U));
        const Dual<2> cover = strip.width > 0.0F ? coverage(edge) : Dual<2>(1.0F);
        const float mean = metal::clamp(air, FLT_EPSILON, 1.0F - FLT_EPSILON);
        const Dual<2> lifted = air > 0.0F ? mix(Dual<2>(air), coverage(-ruggedness(at, float3(pocket), raggedness, branch(seed, 2U)) - normal_quantile(mean)), noise_visibility(at.footprint() / pocket)) : Dual<2>(0.0F);
        const float face = normal_reflectance(body.ior);
        const float gap = metal::sqrt(2.0F * face / (1.0F + face));
        const auto parted = with<&metal_surface_properties::ior>(held.surface, body.ior * (1.0F + gap) / (1.0F - gap));
        const auto freed = [&] { return paned(filled(matte(dielectric_surface(float3(1.0F)), roughness), body, thickness)); };
        const auto stuck = [&] { return submerged(phase_mixed(held.surface, parted, lifted.value), body, roughness, thickness); };
        const Strand_sample pulled = pulls(straight_guide(at, strip.direction));
        const auto sheet = roughened(loose > 0U ? freed() : stuck(), pulled.spread, at);
        const Dual<2> rise = pulled.height + scrim(at) + thickness;
        const Surface_state flat = held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::edge>(sheet, loose > 0U ? rise : held.height, held.coat * (loose > 0U ? 0.0F : following) + rise, max(held.edge, edge)) >> crumpling;
        const auto covered = phase_mixed(held.surface, flat.surface, cover.value);
        const float left = loose > 0U ? held.surface.opacity * cover.value : covered.opacity;
        return held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::constituent>(with<&metal_surface_properties::opacity>(loose > 0U ? flat.surface : covered, left), mix(held.height, flat.height, cover), mix(held.coat, flat.coat, cover), flat.edge, held.constituent + uint(cover.value > 0.5F));
    };
    return thickness > 0.0F ? laid_on() : held;
}

inline auto material_laminate::operator()(const Surface_state held) const -> Surface_state {
    const auto pressed = [&] {
        const auto plate = submerged(held.surface, wear, metal::mix(roughness, 1.0F, matting * held.pores), thickness);
        return held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat>(plate, held.height * embossing, held.coat * embossing + thickness);
    };
    return thickness > 0.0F ? pressed() : held;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_medium material_medium_clear_plastic = {.absorption = {2.0F, 2.0F, 3.0F}, .scattering = {40.0F, 40.0F, 45.0F}, .ior = 1.5F, .dispersion = 0.018F};
PRESET material_medium material_medium_brown_tape = {.absorption = {2600.0F, 9000.0F, 26000.0F}, .scattering = {2200.0F, 2300.0F, 2400.0F}, .ior = 1.49F};
PRESET material_medium material_medium_silver_tape = {.absorption = {9000.0F, 8800.0F, 8500.0F}, .scattering = {60000.0F, 60000.0F, 60000.0F}, .ior = 1.51F};
PRESET material_medium material_medium_blue_tarpaulin = {.absorption = {30000.0F, 9000.0F, 1500.0F}, .scattering = {14000.0F, 14500.0F, 15000.0F}, .ior = 1.51F};
PRESET material_medium material_medium_melamine = {.absorption = {8.0F, 10.0F, 16.0F}, .scattering = {300.0F, 310.0F, 330.0F}, .ior = 1.6F};

PRESET material_strands material_strands_pulls = {.length = 0.03F, .length_spread = 1.5F, .width = 0.0012F, .width_spread = 1.2F, .depth = 0.00003F, .depth_spread = 1.0F, .curvature_spread = 4.0F, .orientation_spread = 0.12F, .density = 0.5F, .density_spread = 2.0F, .taper = 1.0F, .seed = 33U};

PRESET material_sheeting material_sheeting_wrap = {.body = material_medium_clear_plastic, .pulls = material_strands_pulls, .crumpling = {.size = 0.09F, .ratio = 0.7F, .generations = 8U, .tilt = 0.18F, .spread = 0.8F, .radius = 0.0002F, .ridge = 0.00001F, .seed = 31U}, .thickness = 0.000012F, .roughness = 0.04F, .loose = 1U, .seed = 1U};
PRESET material_sheeting material_sheeting_clear_tape = {.body = material_medium_clear_plastic, .strip = {.place = {0.05F, 0.05F}, .width = 0.048F}, .pulls = material_strands_pulls, .thickness = 0.00005F, .roughness = 0.06F, .following = 0.6F, .air = 0.12F, .pocket = 0.006F, .raggedness = 0.45F, .seed = 2U};
PRESET material_sheeting material_sheeting_brown_tape = {.body = material_medium_brown_tape, .strip = {.place = {0.05F, 0.05F}, .width = 0.048F}, .pulls = material_strands_pulls, .thickness = 0.00005F, .roughness = 0.12F, .following = 0.6F, .air = 0.1F, .pocket = 0.008F, .raggedness = 0.45F, .seed = 3U};
PRESET material_sheeting material_sheeting_duct_tape = {.body = material_medium_silver_tape, .strip = {.place = {0.05F, 0.05F}, .width = 0.048F, .length = 0.08F, .tear = 0.0006F, .raggedness = 0.5F}, .scrim = {.pitch = {0.0013F, 0.0032F}, .width = 0.3F, .relief = 0.00003F, .crossing = 0.3F}, .thickness = 0.00023F, .roughness = 0.42F, .following = 0.35F, .pocket = 0.008F, .seed = 4U};
PRESET material_sheeting material_sheeting_tarpaulin = {.body = material_medium_blue_tarpaulin, .scrim = {.pitch = {0.0025F, 0.0025F}, .width = 0.92F, .relief = 0.00006F, .crossing = 0.6F}, .crumpling = {.size = 0.32F, .ratio = 0.7F, .generations = 6U, .tilt = 0.1F, .spread = 0.8F, .radius = 0.0012F, .ridge = 0.0001F, .cracking = 0.25F, .seed = 32U}, .thickness = 0.00018F, .roughness = 0.33F, .loose = 1U, .seed = 5U};

PRESET material_laminate material_laminate_melamine = {.wear = material_medium_melamine, .thickness = 0.0001F, .embossing = 0.35F, .roughness = 0.35F, .matting = 0.4F};
PRESET material_laminate material_laminate_vinyl_plank = {.wear = material_medium_clear_plastic, .thickness = 0.0005F, .embossing = 0.8F, .roughness = 0.28F, .matting = 0.5F};
