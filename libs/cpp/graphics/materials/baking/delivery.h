#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_texel_lanes = sizeof(material_texel) / sizeof(float), material_plane_lanes = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_delivery_lane {
    uint32_t property;
    uint32_t lane;
    float scale;
    float bias;
} material_delivery_lane;

typedef struct material_delivery_lanes {
    material_delivery_lane each[material_plane_lanes];
    uint32_t count;
    uint32_t formed MEANING("1 to give 1 for the coverage of every texel that was formed, on a chart or past it");
    uint32_t missing MEANING("1 to give no number where nothing was formed, in place of what an empty texel holds");
    uint32_t lit MEANING("Bit of each channel whose color the lamp changes");
    shading_lamp_colors light MEANING("What that lamp makes of colors");
} material_delivery_lanes;

typedef struct material_texel_range {
    uint32_t least MEANING("Least value of each lane so far, as a whole number in the order of the values")[material_texel_lanes];
    uint32_t most[material_texel_lanes];
} material_texel_range;

#ifdef __cplusplus
struct Reduced_area {
    Material_area area MEANING("Every formed texel counted whole, so the two sides of a seam average alike");
    float covered MEANING("Coverage of those texels, which one past a chart adds nothing to");
};
#endif

static_assert(sizeof(material_delivery_lanes) == 164U && sizeof(material_texel_range) == 2U * sizeof(material_texel));

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RANGE]

static inline auto ranked(const uint bits) -> uint {
    constexpr uint sign = 0x80000000U;
    return bits == sign ? sign : bits ^ ((bits & sign) != 0U ? ~0U : sign);
}

[[gnu::always_inline]] static inline auto note_range(device material_texel_range& range, const material_texel held, const bool covered) -> void {
    const bool noting = metal::simd_is_first();
    each(Steps<material_texel_lanes>(), [&](const uint lane) {
        const uint rank = ranked(reinterpret_cast<const thread uint*>(&held)[lane]);
        const uint least = metal::simd_min(covered ? rank : ~0U);
        const uint most = metal::simd_max(covered ? rank : 0U);
        const auto lowest = reinterpret_cast<device metal::atomic_uint*>(&range.least[lane]);
        const auto highest = reinterpret_cast<device metal::atomic_uint*>(&range.most[lane]);
        (noting && least < metal::atomic_load_explicit(lowest, metal::memory_order_relaxed)) ? void(metal::atomic_fetch_min_explicit(lowest, least, metal::memory_order_relaxed)) : void();
        (noting && most > metal::atomic_load_explicit(highest, metal::memory_order_relaxed)) ? void(metal::atomic_fetch_max_explicit(highest, most, metal::memory_order_relaxed)) : void();
    });
}

// --- [PLANES]

template <typename Row>
static inline auto delivered_value(const constant material_delivery_lanes& lanes, const Row row, const uint property, const bool lit) -> float4 {
    const float4 held = property_value(row, property);
    const auto shown = [&] {
        const bool body = property == material_property_base || property == material_property_subsurface || property == material_property_color;
        const shading_lamp_colors light = lanes.light;
        return float4(light(held.rgb, body ? mean_level(held.rgb) * property_value(row, uint(material_property_metamerism)) : float4(0.0F)), held.a);
    };
    return lit ? shown() : property == material_property_coverage ? (lanes.formed != 0U ? float4(held != 0.0F) : metal::max(held, 0.0F)) : held;
}

static inline auto delivered_lane(const float4 value, const material_delivery_lane lane, const float) -> float { return value[lane.lane] * lane.scale + lane.bias; }

static inline auto delivered_lane(const float4 value, const material_delivery_lane lane, const uint) -> uint {
    return material_property_is_split(lane.property) && lane.lane == 0U ? uint(value.x) | (uint(value.y) << 16U) : uint(metal::clamp(delivered_lane(value, lane, 0.0F), 0.0F, 0x1.FFFFFEp+31F));
}

static inline auto delivered_lane(const float4 value, const material_delivery_lane lane, const int) -> int {
    return material_property_is_split(lane.property) && lane.lane == 0U ? as_type<int>(delivered_lane(value, lane, 0U))
                                                                        : int(metal::clamp(delivered_lane(value, lane, 0.0F), -0x1p+31F, 0x1.FFFFFEp+30F));
}

static inline auto missing_lane(const float) -> float { return NAN; }

template <typename Channel>
static inline auto missing_lane(const Channel) -> Channel {
    return 0;
}

template <typename Channel, typename Row>
static inline auto delivered(const constant material_delivery_lanes& lanes, const Row row) -> metal::vec<Channel, 4> {
    struct Delivered {
        uint property;
        float4 value;
        metal::vec<Channel, 4> channels;
    };

    const bool formed = lanes.missing == 0U || property_value(row, uint(material_property_coverage)).x != 0.0F;
    const Delivered none{~0U, float4(0.0F), metal::vec<Channel, 4>(Channel(0), Channel(0), Channel(0), Channel(1))};
    return fold(Steps<material_plane_lanes>(lanes.count), none, [&](const uint channel, const Delivered held) {
        const material_delivery_lane lane = lanes.each[channel];
        const float4 value = lane.property == held.property ? held.value : delivered_value(lanes, row, lane.property, (lanes.lit >> channel & 1U) != 0U);
        const auto here = uint4(0U, 1U, 2U, 3U) == channel;
        return Delivered{lane.property, value, metal::select(held.channels, metal::vec<Channel, 4>(formed ? delivered_lane(value, lane, Channel(0)) : missing_lane(Channel(0))), here)};
    }).channels;
}

#endif
