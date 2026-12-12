#include "graphics/imaging/optics/moments.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void box_moments(metal::texture2d<float, metal::access::write> mean [[texture(0)]],
    metal::texture2d<float, metal::access::write> square [[texture(1)]],
    metal::texture2d<float, metal::access::read> values [[texture(2)]],
    metal::texture2d<float, metal::access::read> squares [[texture(3)]],
    constant Box_moments_parameters& window [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const int reach = window.reach;
    const int2 axis(window.across, window.down);
    const bool raw = window.square_values != 0U;
    const int2 first = int2(position) - reach * axis;
    const auto write = [&](const float4 total, const float4 squared) __attribute__((always_inline)) {
        mean.write(total / float(reach + 1), position);
        square.write(squared / float(reach + 1), position);
    };
    const auto moments = [&](const auto& self, const float4 total, const float4 squared, const int tap) -> void {
        const int2 at = first + tap * axis;
        const float4 value = clamped(values, at);
        const float4 second = raw ? value * value : clamped(squares, at);
        const float4 next_sum = total + value;
        const float4 next_square = squared + second;
        return tap < reach ? self(self, next_sum, next_square, tap + 1) : write(next_sum, next_square);
    };
    moments(moments, float4(0.0F), float4(0.0F), 0);
}
