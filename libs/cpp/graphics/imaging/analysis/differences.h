#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { imaging_difference_most_reach = 8U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_difference_role : uint32_t {
    imaging_difference_role_first,
    imaging_difference_role_second,
    imaging_difference_role_picture
    MEANING("Distance of the two colors in Oklab in x, their step in lightness in y, above 0 where the second is lighter, and the coverage of either in w. A scale over x or y colors it")
} imaging_difference_role;

typedef struct imaging_difference {
    metal_packed_float3x2 alignment MEANING("Place in the first picture to place in the second, both from 0 to 1. Outside the second lies nothing");
    shading_color_encoding encoding MEANING("Encoding of both pictures");
    uint32_t reach PARAMETER(
        parameter_unit_pixel, 0U, imaging_difference_most_reach, "Pixels around each place searched for its match in the other picture, so an edge moved by less makes no difference") USUAL(0U, 3U);
} imaging_difference;

static_assert(sizeof(imaging_difference) == 32U && alignof(imaging_difference) == 4U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Passes that measure how far two pictures differ at each pixel of the first") size_t imaging_difference_plan(
    const imaging_difference* difference, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
#else
namespace differences {

// --- [TYPES] ---------------------------------------------------------------------------

struct Step {
    float4 change;
    float coverage;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto seen(const float4 light) -> float4 { return float4(rgb_to_oklab(unpremultiply(light).rgb) * light.a, light.a); }

template <typename First, typename Second>
[[gnu::always_inline]] static inline auto between(const First first, const Second second, const uint most) -> Step {
    constexpr uint widest = 2U * imaging_difference_most_reach + 1U;
    constexpr float unseen = 0x1p-16F;
    const int reach = int(metal::min(most, uint(imaging_difference_most_reach)));
    const uint side = uint(2 * reach + 1);
    const float4 own_first = first(int2(0));
    const float4 own_second = second(int2(0));
    const auto matched = [&](const float4 own, const auto other, const float4 start) {
        const auto nearer = [&](const uint index, const float4 held) {
            const int2 shift = int2(int(index % side), int(index / side)) - reach;
            const auto closer = [&] {
                const float4 found = other(shift) - own;
                return metal::length_squared(found) < metal::length_squared(held) ? found : held;
            };
            return shift.x * shift.x + shift.y * shift.y <= reach * reach ? closer() : held;
        };
        return fold(Steps<widest * widest>(side * side), start, nearer, [&](const float4 held) { return metal::length_squared(held) > unseen; });
    };
    const float4 forward = matched(own_first, second, own_second - own_first);
    const float4 backward = -matched(own_second, first, own_first - own_second);
    return {metal::length_squared(backward) > metal::length_squared(forward) ? backward : forward, metal::max(own_first.a, own_second.a)};
}

}
#endif
