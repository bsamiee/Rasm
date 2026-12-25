#pragma once

#include "../../shading/substances.h"
#include "../stage.h"
#include "../../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_bead_sizes = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.02F) material_beads {
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Diameter of the largest bead") USUAL(0.00004F, 0.001F);
    float share PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Area beads and their sockets take, 0 for none") USUAL(0.0F, 0.6F);
    float sunk PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth a bead sank into the film over its diameter") USUAL(0.4F, 0.8F);
    float lost PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the beads traffic tore out, each leaving its socket");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Index of refraction of a bead, which sets how much its face mirrors. The cone and skirt follow from it, so all 3 change together");
    float cone PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the sharp cone rays near the middle of a bead return in") USUAL(0.06F, 0.4F);
    float skirt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the returned light in the wide lobe of the rays near its rim");
    float skirt_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the cone and 1") USUAL(0.0F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face of a bead");
    uint32_t halvings PARAMETER(parameter_unit_one, 0, material_bead_sizes, "Halvings from the largest bead to the smallest, each size taking an equal share");
    uint32_t seed MEANING("Draw of the beads");
    STAGE
} material_beads;

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_beads material_beads_road SOURCE("Cone and skirt fitted to rays traced through a ball that reflects at its back, weighed by area and Fresnel losses") = {.size = 0.00085F, .share = 0.4F, .sunk = 0.56F, .lost = 0.2F, .ior = 1.5F, .cone = 0.39F, .roughness = 0.05F, .halvings = 2U, .seed = 1U};
PRESET material_beads material_beads_sheeting SOURCE("Cone and skirt fitted to rays traced through a ball that reflects at its back, weighed by area and Fresnel losses") = {.size = 0.00007F, .share = 0.8F, .sunk = 0.5F, .ior = 1.92F, .cone = 0.087F, .skirt = 0.465F, .skirt_spread = 0.238F, .roughness = 0.03F, .halvings = 1U, .seed = 2U};

#ifdef __METAL_VERSION__

#include "../../shading/strewing.h"
#include "../weathering/handling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_beads::operator()(const Surface_state held) const -> Surface_state {
    struct Seated {
        Dual<2> rise;
        float cover = 0.0F;
        float seen = 0.0F;
    };

    const float loose = 1.0F - lost;
    const float draft = 2.0F * sunk - 1.0F;
    const float hole = 1.0F - draft * draft;
    const float disc = draft > 0.0F ? hole : 1.0F;
    const float cut = 2.0F / 3.0F * (1.0F - metal::abs(draft * draft * draft));
    const float standing = (draft > 0.0F ? cut : 2.0F / 3.0F) - draft * disc;
    const float empty = cut + draft * hole;
    const auto seated = [&](const Seated before, const Strewn<2> bead) {
        const bool torn = bead.draw.y < lost;
        const Dual<2> distance = length(bead.local);
        const Dual<2> ball = sqrt(max(1.0F - distance * distance, 0.0F));
        const Dual<2> cover = coverage((distance - metal::sqrt(torn ? hole : disc)) * bead.radius);
        const Dual<2> rise = (torn ? -ball - draft : ball - draft) * cover * bead.radius;
        return Seated{metal::abs(rise.value) > metal::abs(before.rise.value) ? rise : before.rise, metal::max(before.cover, torn ? 0.0F : cover.value), before.seen};
    };
    const auto joined = [&](const Seated before, const Seated drawn, const Strewn_level level) {
        const Dual<2> sockets = level.bowls(metal::sqrt(lost) * (1.0F + draft));
        const Dual<2> far(level.share * (1.0F - level.seen) * level.radius * (loose * standing - lost * empty), float2(0.0F), metal::float2x2(0.0F), 0.0F, sockets.slope_variance);
        const float covered = metal::mix(1.0F - metal::exp(-level.share * disc * loose), drawn.cover, level.seen);
        return Seated{before.rise + drawn.rise * level.seen + far, before.cover + covered * (1.0F - before.cover), before.seen + level.share * level.seen};
    };
    const auto beaded = [&] {
        const Seated found = strewn<2>(Strewing{.share = share, .size = size, .levels = metal::min(halvings, uint(material_bead_sizes)) + 1U}, held.stock, seed, Seated{}, seated, joined);
        const auto returned = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness, &metal_surface_properties::haze, &metal_surface_properties::haze_spread, &metal_surface_properties::retroreflection>(
            held.surface, float4(metal::mix(held.surface.base.rgb, held.surface.conductor.rgb, held.surface.conductor.a), 1.0F), packed_float3(1.0F), cone, skirt, skirt_spread, 1.0F);
        return held.raised(found.rise).replaced(overlaid(returned, float3(1.0F), ior, metal::mix(1.0F, roughness, metal::saturate(found.seen / share)), size), found.cover, held.constituent + 1U);
    };
    return share > 0.0F ? beaded() : held;
}

#endif
