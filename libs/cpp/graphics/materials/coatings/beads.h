#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "data/parameters/vectors.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_bead_sizes = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.02F) SUBJECT(form) material_beads {
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Diameter of the largest bead") USUAL(0.00004F, 0.001F);
    float share PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Area beads and their sockets take, 0 for none") USUAL(0.0F, 0.6F);
    float sunk PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth a bead sank into the film over its diameter") USUAL(0.4F, 0.8F);
    float lost PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the beads traffic tore out, each leaving its socket");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Index of refraction of a bead, which sets how much its face mirrors and how narrowly it sends light back, sharpest near 1.95")
        USUAL(1.5F, 1.93F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face of a bead");
    uint32_t halvings PARAMETER(parameter_unit_one, 0, material_bead_sizes, "Halvings from the largest bead to the smallest, each size taking an equal share");
    uint32_t seed SEED("Draw of the beads");
    STAGE
} material_beads;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_beads::operator()(const Surface_state held) const -> Surface_state {
    struct Bead_sample {
        Dual<2> rise;
        float cover = 0.0F;
        float seen = 0.0F;
    };

    constexpr float2 focus(0.16F, 0.88F);
    constexpr float sharpest = 0.06F;
    constexpr float rimmed = 0.095F;
    constexpr float skirt = 0.7F;
    constexpr float skirt_spread = 0.24F;
    const float astray = 2.0F / ior - 1.0F;
    const float blur = metal::abs(astray);
    const float cone = metal::clamp(metal::sqrt(blur * (focus.x + focus.y * blur)), sharpest, 1.0F);

    const float loose = 1.0F - lost;
    const float draft = 2.0F * sunk - 1.0F;
    const float hole = 1.0F - draft * draft;
    const float disc = draft > 0.0F ? hole : 1.0F;
    const float cut = 2.0F / 3.0F * (1.0F - metal::abs(draft * draft * draft));
    const float standing = (draft > 0.0F ? cut : 2.0F / 3.0F) - draft * disc;
    const float empty = cut + draft * hole;
    const auto sample_bead = [&](const Bead_sample before, const Boolean_element<2>& bead) {
        const bool torn = bead.draw.y < lost;
        const float region = torn ? hole : disc;
        const auto cap = [&] {
            const Disc_moments rim = disc_moments(with<&Boolean_element<2>::local>(bead, bead.local * metal::rsqrt(region)));
            const Dual<2> cover = rim.covered().without_unresolved_variance();
            const Dual<2> square = rim.bowl() * region + cover * (1.0F - region);
            const Dual<2> ball = sqrt(max(square * cover, 0.0F));
            const Dual<2> rise = ((torn ? -ball : ball) - draft * cover) * bead.radius;
            return Bead_sample{metal::abs(rise.value) > metal::abs(before.rise.value) ? rise : before.rise, metal::max(before.cover, torn ? 0.0F : cover.value), before.seen};
        };
        return region > 0.0F ? cap() : before;
    };
    const auto combine_bead_sizes = [&](const Bead_sample& before, const Bead_sample drawn, const Boolean_level level) {
        const Dual<2> sockets = level.bowls(metal::sqrt(lost) * (1.0F + draft));
        const Dual<2> far(level.share * (1.0F - level.seen) * level.radius * (loose * standing - lost * empty), float2(0.0F), metal::float2x2(0.0F), 0.0F, sockets.slope_covariance);
        const float covered = metal::mix(1.0F - level.bare(disc * loose), drawn.cover, level.seen);
        return Bead_sample{before.rise + drawn.rise * level.seen + far, before.cover + covered * (1.0F - before.cover), before.seen + level.share * level.seen};
    };
    const auto apply_beads = [&]() __attribute__((always_inline)) {
        const Bead_sample found = boolean_fold<2>(
            Boolean_model{.share = share, .size = size, .levels = metal::min(halvings, uint(material_bead_sizes)) + 1U}, held.stock, seed, Bead_sample{}, sample_bead, combine_bead_sizes);
        const auto returned = hazed(with<&shading_surface_properties::conductor,
                                        &shading_surface_properties::conductor_weight,
                                        &shading_surface_properties::edge,
                                        &shading_surface_properties::roughness,
                                        &shading_surface_properties::retroreflection>(held.surface, float4(shading_surface_color(held.surface), 1.0F), 1.0F, packed_float3(1.0F), cone, 1.0F),
            skirt * (1.0F - metal::smoothstep(0.0F, rimmed, astray)),
            skirt_spread);
        return held.raised(found.rise).replaced(overlaid(returned, float3(1.0F), ior, metal::mix(1.0F, roughness, metal::saturate(found.seen / share)), size), found.cover, held.constituent + 1U);
    };
    return size * share > 0.0F ? apply_beads() : held;
}

#endif
