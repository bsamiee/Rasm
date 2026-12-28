#pragma once

#include "grading.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { match_bins = 256U, imaging_match_regions = 8U, imaging_match_references = 16U };

typedef struct Color_match_round {
    uint32_t round MEANING("Directions matched so far. The first starts from the picture as it is");
    uint32_t seed SEED("Set of directions and sample places");
    float adaptation MEANING("Share of the difference closed along each direction, 0 to 1");
    float span MEANING("Oklab distance from gray the histograms reach");
    float clipping MEANING("Light at which a channel stops recording. Clipped pixels are left out, as their color is unknown");
} Color_match_round;

typedef struct SUBJECT(color) Color_match {
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the whole match applied");
    float tone PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light and contrast taken from the reference");
    float color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of cast and palette taken from the reference");
    float limit PARAMETER(parameter_unit_one, 1e-3F, 4.0F, "Greatest change of any color as an Oklab distance, approached smoothly") USUAL(0.05F, 0.5F);
    float neutral_protection PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color change kept off grays");
    float neutral_reach PARAMETER(parameter_unit_one, 1e-3F, 1.0F, "Oklab chroma at which a color stops counting as gray") USUAL(0.01F, 0.1F);
    packed_float3 protected_color MEANING("Oklab color to leave alone, such as skin");
    float protected_reach PARAMETER(parameter_unit_one, 1e-3F, 1.0F, "Oklab distance over which that color is left alone") USUAL(0.02F, 0.3F);
    float protection PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the change kept off that color");
} Color_match;

typedef struct SUBJECT(color) imaging_match_fit {
    uint32_t rounds PARAMETER(parameter_unit_one, 1U, 256U, "Directions of color matched in turn") USUAL(8U, 32U);
    uint32_t side PARAMETER(parameter_unit_one, 2U, 128U, "Entries along a side of the table of changes") USUAL(17U, 33U);
    uint32_t smoothing PARAMETER(parameter_unit_one, 0U, 64U, "Times the table is smoothed, which keeps neighboring colors together") USUAL(0U, 4U);
    uint32_t seed SEED("Set of directions and sample places");
    float adaptation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the difference closed along each direction") USUAL(0.5F, 1.0F);
    float span PARAMETER(parameter_unit_one, 0.1F, 8.0F, "Oklab distance from gray the two pictures are compared over") USUAL(1.0F, 2.0F);
    float clipping PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light at which a channel stops recording. Clipped pixels are left out, as their color is unknown") USUAL(0.9F, 16.0F);
    float peak PARAMETER(parameter_unit_one, 1e-3F, 1e4F, "Light the table reaches. A brighter color changes as the brightest there does") USUAL(1.0F, 16.0F);
} imaging_match_fit;

typedef struct imaging_match_round {
    imaging_match_fit fit;
    uint32_t round MEANING("Directions matched so far");
} imaging_match_round;

typedef struct imaging_match_pass {
    uint32_t regions MEANING("Regions, whose rows follow this record");
    float peak;
} imaging_match_pass;

typedef struct imaging_match_row {
    Color_match change;
    uint32_t first_anchor;
    uint32_t anchors;
} imaging_match_row;

static_assert(sizeof(Color_match_round) == 20U && alignof(Color_match_round) == 4U);
static_assert(sizeof(Color_match) == 44U && alignof(Color_match) == 4U);
static_assert(sizeof(imaging_match_fit) == 32U && sizeof(imaging_match_round) == 36U && sizeof(imaging_match_pass) == 8U);
static_assert(sizeof(imaging_match_row) == 52U && alignof(imaging_match_row) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(closed))) imaging_match_role : uint32_t {
    imaging_match_role_scene MEANING("Picture to change, in linear light with Rec.709 primaries, premultiplied by its coverage") = 0U,
    imaging_match_role_picture MEANING("The finished picture") = 1U,
    imaging_match_role_kept MEANING("Share of each pixel, in red, that keeps its own color") = 2U,
    imaging_match_role_mattes MEANING("First of the mattes, one for each region: its share of each pixel, in red. A region without one takes what the others leave") = 3U,
    imaging_match_role_changes
        MEANING("First of the tables, one for each region: the change of each color in Oklab. Taken from one frame and given to the rest of a shot, it keeps the match from drifting") =
            imaging_match_role_mattes
        + imaging_match_regions,
    imaging_match_role_references MEANING("First of the reference pictures, in light as the scene") = imaging_match_role_changes + imaging_match_regions,
    imaging_match_role_reference_mattes MEANING("First of the mattes of the reference pictures: the share of each pixel that counts, in red") = imaging_match_role_references + imaging_match_references
} imaging_match_role;

typedef struct imaging_match_region {
    Color_match change MEANING("How far the region follows its references");
    uint32_t references MEANING("Reference pictures of the region, which take turns. They come after those of the regions before");
    uint32_t anchors MEANING("Colors of the region that have to arrive, such as a gray card seen in both pictures. They come after those of the regions before");
} imaging_match_region;

typedef struct imaging_match {
    imaging_match_fit fit;
    const imaging_match_region* _Nullable regions;
    size_t region_count;
    const Imaging_color_move* _Nullable anchors
        MEANING("Oklab color in the picture, the color it is in the reference, and how far around it the rest follows. An infinite reach carries the whole region. No protection holds an anchor back");
    size_t anchor_count;
} imaging_match;

[[gnu::nothrow]] MEANING("Gives each region of a picture the colors of its own references, in one pass over the picture") size_t imaging_match_plan(
    const imaging_match* match, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__
namespace color_matching {

static inline auto direction(const uint round, const uint seed) -> float3 { return sample_sequence(uint2(0U), round, seed)(0U).sphere(); }

template <typename Cumulative>
static inline auto correction(const uint bin, const uint bins, const Cumulative cumulative) -> float {
    const float2 totals = cumulative(bins - 1U);
    const auto moved = [&](const uint held) {
        const float place = (float(held) + 0.5F) / float(bins);
        const float before = held > 0U ? cumulative(held - 1U).x : 0.0F;
        const float target = metal::min(0.5F * (before + cumulative(held).x) * (totals.y / totals.x), totals.y);
        const uint found = partition_point(0U, bins - 1U, [&](const uint at) { return cumulative(at).y < target; });
        const float through = cumulative(found).y;
        const auto interpolated = [&] {
            const float below = found > 0U ? cumulative(found - 1U).y : 0.0F;
            return (float(found) + (target - below) / (through - below)) / float(bins);
        };
        const auto gap = [&] {
            const uint end = partition_point(found + 1U, bins, [&](const uint at) { return cumulative(at).y <= target; });
            return metal::clamp(place, target > 0.0F ? float(found + 1U) / float(bins) : 0.0F, float(end) / float(bins));
        };
        return (through > target ? interpolated() : gap()) - place;
    };
    const auto between = [&] {
        const float through = cumulative(bin).x;
        const uint below = partition_point(0U, bin, [&](const uint at) { return cumulative(at).x < through; });
        const uint above = partition_point(bin, bins, [&](const uint at) { return cumulative(at).x <= through; });
        const uint2 held(through > 0.0F ? below : above, above < bins ? above : below);
        return metal::mix(moved(held.x), moved(held.y), safe_div(float(bin) - float(held.x), float(held.y - held.x)));
    };
    return metal::all(totals > 0.0F) ? between() : 0.0F;
}

struct Displacement_lattice {
    metal::texture2d<float, metal::access::sample> values;
    uint side;

    Displacement_lattice(const metal::texture2d<float, metal::access::sample> stored)
        : values(stored), side(stored.get_height()) {}

    static auto node(const uint2 texel, const uint count) -> uint3 { return uint3(texel.x % count, texel.y, texel.x / count); }

    auto at(const int3 cell) const -> float3 { return values.read(uint2(cell.xy) + uint2(uint(cell.z) * side, 0U)).rgb; }

    auto operator()(const float3 rgb) const -> float3 {
        constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
        const float3 place = metal::powr(metal::saturate(rgb), 1.0F / 3.0F) * float(side - 1U);
        const float slice = metal::min(metal::floor(place.z), float(side - 2U));
        const auto sliced = [&](const float layer) { return values.sample(linear, place.xy + 0.5F + float2(layer * float(side), 0.0F)).rgb; };
        return metal::mix(sliced(slice), sliced(slice + 1.0F), place.z - slice);
    }
};

static inline auto limited(const float3 lab, const float3 displacement, const Color_match settings) -> float3 {
    const float chroma = metal::length(lab.yz) / settings.neutral_reach;
    const float gray = settings.neutral_protection / (1.0F + chroma * chroma);
    const float3 offset = (lab - float3(settings.protected_color)) / settings.protected_reach;
    const float held = settings.protection * metal::exp(-0.5F * metal::length_squared(offset));
    const float3 change = displacement * (settings.strength * (1.0F - held)) * float2(settings.tone, settings.color * (1.0F - gray)).xyy;
    const float excess = metal::length(change) / settings.limit;
    return change / metal::sqrt(1.0F + excess * excess);
}

}
#endif
