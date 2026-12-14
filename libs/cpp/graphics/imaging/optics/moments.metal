#include <metal_stdlib>

#include "graphics/imaging/optics/moments.h"
#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void box_moments(metal::texture2d<float, metal::access::write> mean [[texture(0)]],
    metal::texture2d<float, metal::access::write> square [[texture(1)]],
    metal::texture2d<float, metal::access::sample> values [[texture(2)]],
    metal::texture2d<float, metal::access::sample> squares [[texture(3)]],
    constant Box_moments_parameters& window [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const bool raw = window.square_values != 0U;
    const int count = window.reach + 1;
    const float2 axis = float2(window.across, window.down);
    const float2 first = float2(position) + 0.5F - float(window.reach) * axis;
    const auto write = [&](const metal::float2x4 sums) __attribute__((always_inline)) {
        mean.write(sums[0] / float(count), position);
        square.write(sums[1] / float(count), position);
    };
    const auto taken = [&](const int tap) -> metal::float2x4 {
        const float share = raw ? 1.0F : float(metal::min(count - tap, 2));
        const float2 at = first + (float(tap) + 0.5F * (share - 1.0F)) * axis;
        const float4 value = share * values.sample(linear_clamp, at);
        return metal::float2x4(value, raw ? value * value : share * squares.sample(linear_clamp, at));
    };
    const auto summed = [&](const auto& self, const metal::float2x4 sums, const int tap) -> void { return tap < count ? self(self, sums + taken(tap), tap + (raw ? 1 : 2)) : write(sums); };
    summed(summed, metal::float2x4(0.0F), 0);
}
