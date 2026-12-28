#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_spot_sizes = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_spots {
    packed_float3 color COLOR("Color of the palest spot, linear Rec.709");
    packed_float3 dark COLOR("Color of the darkest spot, linear Rec.709");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a spot that reflects as metal in the color of the palest");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground a spot hides, 0 leaving its relief alone");
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the solid ground a spot opens to liquids");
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
    auto settled(const Surface_state held, const Dual<2> kept, const Dual<2> amplitude = 1.0F) const -> Surface_state;
#endif
    STAGE
} material_spots;

typedef struct ROLE(substance, 0.1F) material_matrix {
    packed_float3 color COLOR("Color of the matrix, linear Rec.709");
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matrix that is open pore") USUAL(0.0F, 0.5F);
    material_spots sand;
    material_spots grit;
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of a broken face") USUAL(0.0F, 0.001F);
    float pitch PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Longest distance between rises") USUAL(0.002F, 0.03F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Height each halving of that distance keeps, down to 0.1 mm, where the roughness takes over") USUAL(0.45F, 0.6F);
    float skin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that relief a formed face smooths away");
    float mottle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone from uneven mixing") USUAL(0.02F, 0.3F);
    float patch PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between patches of tone") USUAL(0.01F, 0.1F);
    float marbling PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Tone each halving of that distance keeps") USUAL(0.5F, 0.85F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the dry matrix") USUAL(0.6F, 0.95F);
    uint32_t seed MEANING("Draw of the batch");
#ifdef __METAL_VERSION__
    auto formed(const Surface_state held, const Dual<2> wear, const Dual<2> openness = 1.0F, const metal::float3x3 bend = metal::float3x3(0.0F)) const -> Surface_state;
#endif
    STAGE
} material_matrix;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/pigment.h"
#include "graphics/shading/strewing.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint Count, typename Weight>
static inline auto weighted_index(const Steps<Count> choices, const float rank, const float total, const Weight weight) -> uint {
    struct Cumulative_weight {
        float total_weight;
        uint index;
    };

    const float target = metal::min(rank, 1.0F - FLT_EPSILON) * total;
    return fold(
        choices,
        Cumulative_weight{},
        [&](const uint index, const Cumulative_weight held) {
            const float share = weight(index);
            return Cumulative_weight{held.total_weight + share, share > 0.0F ? index : held.index};
        },
        [&](const Cumulative_weight held) { return held.total_weight <= target; })
        .index;
}

static inline auto uneven(const Dual<2> field) -> Unevenness<float> { return {field.value, metal::saturate(1.0F - field.variance)}; }

static inline auto exceeding(const Dual<2> field, const float threshold, const float blend = 0.0F) -> Dual<2> {
    constexpr float densest = 0.5F * M_2_SQRTPI_F * M_SQRT1_2_F;
    const float width = metal::sqrt(field.variance + (metal::length_squared(field.slope) + blend * blend) / 12.0F + FLT_MIN);
    const float beyond = (threshold - field.value) / width;
    const float area = normal_survival(beyond);
    const float density = densest * metal::exp(-0.5F * beyond * beyond);
    const Dual<2> deviation(width, field.curvature * (field.slope / (12.0F * width)));
    return density > 0.0F ? ((field - threshold) / deviation).mapped(area, density, beyond * density) : Dual<2>(area);
}

static inline auto tinted(const float3 color, const float3 tint) -> float3 {
    constexpr float palest = 0.98F;
    const float3 held = metal::min(color, palest);
    return deep_reflectance(absorption_ratio(held) * metal::powr(tint, (held + 1.0F) / (held - 1.0F)), float3(1.0F));
}

// --- [SPOTS]

inline auto material_spots::settled(const Surface_state held, const Dual<2> kept, const Dual<2> amplitude) const -> Surface_state {
    constexpr float least = 0.5F;
    constexpr float outline = 0.6F;
    constexpr float widest = 2.0F;

    struct Spot_sample {
        Dual<2> cover;
        float tone = 0.0F;
        Dual<2> rise;
    };

    const float2 down = bearing(fall);
    const auto run = [&](const float3 step) { return float3(metal::dot(step.xy, down) / (1.0F + running), wedge(down, step.xy), step.z); };
    const Surface_location at{run(held.stock.point), run(held.stock.dx), run(held.stock.dy)};
    const auto formed = [&] {
        const Dual<2> reach = saturate((held.coat - held.height) * (2.0F / depth) - 1.0F);
        return reach * (reach * (3.0F - 2.0F * reach));
    };
    const Dual<2> retained = depth > 0.0F ? kept * formed() : kept;
    const auto scattered = [&] {
        const float stray = metal::min(widest * raggedness, 1.0F - 0.5F * grading);
        const Dual<2> ragged = raggedness > 0.0F ? max(ruggedness(at, size, outline, branch(seed, 1U)) * raggedness, -stray) : Dual<2>();
        const auto painted = [&](const Spot_sample before, const Strewn<2> spot) {
            const Dual<2> distance = length(spot.local) + ragged;
            const Dual<2> cover = coverage((distance - 1.0F) * spot.radius, grading * spot.radius);
            const Dual<2> crown = max(1.0F - squared(distance), 0.0F) * (relief * spot.radius);
            const bool higher = metal::abs(crown.value) > metal::abs(before.rise.value);
            return Spot_sample{max(before.cover, cover), cover.value > before.cover.value ? cover.value * spot.draw.y : before.tone, higher ? crown : before.rise};
        };
        const auto joined = [&](const Spot_sample before, const Spot_sample drawn, const Strewn_level level) {
            const Dual<2> lost = level.covered();
            const Dual<2> open = 1.0F - before.cover;
            return Spot_sample{
                before.cover + open * (lost + level.seen * drawn.cover),
                before.tone + open.value * (0.5F * lost.value + level.seen * drawn.tone),
                before.rise + drawn.rise * level.seen + level.bowls(relief)
            };
        };
        const Strewing law{.share = share, .size = size, .least = least, .levels = metal::min(halvings, uint(material_spot_sizes)) + 1U, .stray = stray + 0.5F * grading};
        return strewn<2>(law, at, seed, Spot_sample{}, painted, joined);
    };
    const auto spotted = [&] {
        const Spot_sample found = scattered();
        const Dual<2> area = found.cover * retained;
        const float hidden = area.value * opacity;
        const float3 tint = metal::mix(float3(dark), float3(color), safe_div(found.tone, found.cover.value));
        const auto spot = with<&metal_surface_properties::base, &metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(
            held.surface, float4(tint, 1.0F), float4(tint, metalness), float3(1.0F), roughness);
        return held.with<&Surface_state::surface, &Surface_state::pores>(hidden > 0.0F ? phase_mixed(held.surface, spot, hidden) : held.surface, mix(held.pores, 1.0F, area * opening))
            .raised(found.rise * retained * amplitude);
    };
    return share * size * retained.value > 0.0F ? spotted() : held;
}

inline auto material_spots::operator()(const Surface_state held) const -> Surface_state { return settled(held, 1.0F); }

// --- [MATRIX]

inline auto material_matrix::formed(const Surface_state held, const Dual<2> wear, const Dual<2> openness, const metal::float3x3 bend) const -> Surface_state {
    const Dual<2> rough = ruggedness(held.stock, pitch, persistence, branch(seed, 1U), bend) * (relief * openness * (1.0F - skin * (1.0F - wear)));
    const Dual<2> mixed = ruggedness(held.stock, patch, marbling, branch(seed, 2U), bend);
    const auto surface = with<&metal_surface_properties::base, &metal_surface_properties::diffuse_roughness, &metal_surface_properties::roughness>(
        dielectric_surface(), float4(tinted(float3(color), float3(uneven(mixed)(mottle))), 1.0F), roughness, roughness);
    return held.with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear>(surface, porosity * openness, wear.value).raised(rough) >> sand >> grit;
}

inline auto material_matrix::operator()(const Surface_state held) const -> Surface_state { return formed(held, held.wear); }

#endif
