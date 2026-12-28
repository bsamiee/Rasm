#pragma once

#include "graphics/materials/texel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_texel_lanes = sizeof(material_texel) / sizeof(float), material_plane_lanes = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Delivery_lane {
    uint32_t property;
    uint32_t lane;
    float scale;
    float bias;
} Delivery_lane;

typedef struct Delivery_lanes {
    Delivery_lane each[material_plane_lanes];
    uint32_t count;
    uint32_t reserved[3];
} Delivery_lanes;

typedef struct Texel_range {
    uint32_t least[material_texel_lanes] MEANING("Least value of each lane so far, as a whole number in the order of the values");
    uint32_t most[material_texel_lanes];
} Texel_range;

static_assert(sizeof(Delivery_lanes) == 80U && sizeof(Texel_range) == 2U * sizeof(material_texel));

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/iteration.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RANGE]

static inline auto ranked(const uint bits) -> uint {
    constexpr uint sign = 0x80000000U;
    return bits == sign ? sign : bits ^ ((bits & sign) != 0U ? ~0U : sign);
}

// --- [PLANES]

static inline auto delivered_lane(const float4 value, const Delivery_lane lane, const float) -> float { return value[lane.lane] * lane.scale + lane.bias; }

static inline auto delivered_lane(const float4 value, const Delivery_lane lane, const uint) -> uint {
    return material_property_is_split(lane.property) && lane.lane == 0U ? uint(value.x) | (uint(value.y) << 16U) : uint(metal::clamp(delivered_lane(value, lane, 0.0F), 0.0F, 0x1.FFFFFEp+31F));
}

static inline auto delivered_lane(const float4 value, const Delivery_lane lane, const int) -> int {
    return material_property_is_split(lane.property) && lane.lane == 0U ? as_type<int>(delivered_lane(value, lane, 0U))
                                                                        : int(metal::clamp(delivered_lane(value, lane, 0.0F), -0x1p+31F, 0x1.FFFFFEp+30F));
}

template <typename Channel, typename Row>
static inline auto delivered(const constant Delivery_lanes& lanes, const Row row) -> metal::vec<Channel, 4> {
    struct Delivered {
        uint property;
        float4 value;
        metal::vec<Channel, 4> channels;
    };

    const Delivered none{~0U, float4(0.0F), metal::vec<Channel, 4>(Channel(0), Channel(0), Channel(0), Channel(1))};
    return fold(Steps<material_plane_lanes>(lanes.count), none, [&](const uint channel, const Delivered held) {
        const Delivery_lane lane = lanes.each[channel];
        const float4 value = lane.property == held.property ? held.value : property_value(row, lane.property);
        const auto here = uint4(0U, 1U, 2U, 3U) == channel;
        return Delivered{lane.property, value, metal::select(held.channels, metal::vec<Channel, 4>(delivered_lane(value, lane, Channel(0))), here)};
    }).channels;
}

#endif
