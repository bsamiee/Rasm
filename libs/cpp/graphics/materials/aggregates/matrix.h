#pragma once

#include "../structure/relief.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_spot_sizes = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_spots {
    simd_float4 color COLOR("Color of the palest spot, linear Rec.709, and the share of it that reflects as metal");
    simd_float4 dark COLOR("Color of the darkest spot, linear Rec.709, and the share of the ground a spot hides");
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Diameter of the largest spot across the way it ran") USUAL(0.0003F, 0.006F);
    float share PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Area all of them take") USUAL(0.0F, 0.6F);
    float relief PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Rise of a spot over its radius, a pit below 0") USUAL(-0.6F, 0.6F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the outline over the radius") USUAL(0.0F, 0.3F);
    float grading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius over which a spot fades out");
    float running PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Further length of a spot over its width where the melt ran");
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the melt ran in");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of film a spot needs before it forms, 0 for none");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a spot");
    uint32_t halvings PARAMETER(parameter_unit_one, 0, material_spot_sizes, "Halvings from the largest spot to the smallest, each size taking an equal share");
    uint32_t seed MEANING("Draw of the spots");
#ifdef __METAL_VERSION__
    auto settled(const Surface_state held, const float kept) const -> Surface_state;
#endif
    STAGE
} material_spots;

typedef struct ROLE(substance, 0.1F) material_matrix {
    simd_float4 color COLOR("Color of the matrix, linear Rec.709, and its porosity");
    material_spots sand;
    material_spots grit;
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of a broken face") USUAL(0.0F, 0.002F);
    float pitch PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Longest distance between rises") USUAL(0.002F, 0.03F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Height each halving of that distance keeps") USUAL(0.45F, 0.75F);
    float skin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that relief a formed face smooths away");
    float mottle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone from uneven mixing") USUAL(0.02F, 0.3F);
    float patch PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between patches of tone") USUAL(0.01F, 0.1F);
    float marbling PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Tone each halving of that distance keeps") USUAL(0.5F, 0.85F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the dry matrix") USUAL(0.6F, 0.95F);
    uint32_t seed MEANING("Draw of the batch");
    STAGE
} material_matrix;

#ifdef __METAL_VERSION__

#include "../../shading/fields.h"
#include "../../shading/strewing.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_spots::settled(const Surface_state held, const float kept) const -> Surface_state {
    constexpr float least = 0.5F;
    constexpr float outline = 0.6F;

    struct Gathered {
        float cover = 0.0F;
        float tone = 0.5F;
        Dual<2> rise;
    };

    const float2 down = bearing(fall);
    const auto run = [&](const float3 step) { return float3(metal::dot(step.xy, down) / (1.0F + running), wedge(down, step.xy), step.z); };
    const Surface_location at{run(held.stock.point), run(held.stock.dx), run(held.stock.dy)};
    const float formed = depth > 0.0F ? metal::smoothstep(0.5F * depth, depth, held.coat.value - held.height.value) : 1.0F;
    const auto scattered = [&] {
        const Dual<2> ragged = raggedness > 0.0F ? ruggedness(at, size, outline, branch(seed, 1U)) * raggedness : Dual<2>();
        const auto painted = [&](const Gathered before, const Strewn<2> spot) {
            const Dual<2> distance = length(spot.local) + ragged;
            const float cover = coverage((distance - 1.0F) * spot.radius, grading * spot.radius).value;
            const Dual<2> crown = max(1.0F - distance * distance, 0.0F) * (relief * spot.radius);
            const bool higher = metal::abs(crown.value) > metal::abs(before.rise.value);
            return Gathered{metal::max(before.cover, cover), cover > before.cover ? spot.draw.y : before.tone, higher ? crown : before.rise};
        };
        const auto joined = [&](const Gathered before, const Gathered drawn, const Strewn_level level) {
            const float lost = (1.0F - level.seen) * level.share;
            const float cover = lost + level.seen * drawn.cover;
            const Dual<2> mean(0.25F * lost * level.size * relief, float2(0.0F), metal::float2x2(0.0F), 0.0F, 2.0F * lost * relief * relief);
            return Gathered{metal::max(before.cover, cover), level.seen * drawn.cover > before.cover ? drawn.tone : before.tone, before.rise + drawn.rise * level.seen + mean};
        };
        const Strewing law{.share = share, .size = size, .least = least, .levels = metal::min(halvings, uint(material_spot_sizes)) + 1U};
        return strewn<2>(law, at, seed, Gathered{}, painted, joined);
    };
    const auto spotted = [&] {
        const Gathered found = scattered();
        const float hidden = found.cover * dark.a * formed * kept;
        auto spot = held.surface;
        spot.base = float4(metal::mix(dark.rgb, color.rgb, found.tone), 1.0F);
        spot.conductor = float4(spot.base.rgb, color.a);
        spot.edge = float3(1.0F);
        spot.roughness = roughness;
        return held.with<&Surface_state::surface>(hidden > 0.0F ? phase_mixed(held.surface, spot, hidden) : held.surface).raised(found.rise * (formed * kept));
    };
    return share > 0.0F && formed * kept > 0.0F ? spotted() : held;
}

inline auto material_spots::operator()(const Surface_state held) const -> Surface_state { return settled(held, 1.0F); }

inline auto material_matrix::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> rough = ruggedness(held.stock, pitch, persistence, branch(seed, 1U)) * (relief * (1.0F - skin * (1.0F - held.wear)));
    const float tone = mottle * ruggedness(held.stock, patch, marbling, branch(seed, 2U)).value;
    auto surface = dielectric_surface();
    surface.base = float4(color.rgb * metal::exp(tone), 1.0F);
    surface.diffuse_roughness = roughness;
    surface.roughness = roughness;
    return held.with<&Surface_state::surface, &Surface_state::pores>(surface, color.a).raised(rough) >> sand >> grit;
}

#endif
