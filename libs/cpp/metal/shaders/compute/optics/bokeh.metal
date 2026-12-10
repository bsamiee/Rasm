#include <metal_stdlib>

#include "metal/shaders/compute/optics/filtering.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bokeh_magnitude(Write output [[texture(0)]], Read radius [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(float4(metal::abs(radius.read(position).r)), position);
}

[[kernel]] void bokeh_radii(Write output [[texture(0)]], Read radius [[texture(1)]], Read blurred [[texture(2)]], const uint2 position [[thread_position_in_grid]]) {
    const float signed_radius = radius.read(position).r;
    output.write(float4(metal::copysign(metal::min(metal::abs(signed_radius), blurred.read(position).r), signed_radius)), position);
}

[[kernel]] void bokeh_gather(Write output [[texture(0)]],
                             Read source [[texture(1)]],
                             Read radii [[texture(2)]],
                             Read extremes [[texture(3)]],
                             constant rasm_metal_bokeh_gather_parameters& parameters [[buffer(0)]],
                             constant rasm_metal_grid_origin& origin [[buffer(1)]],
                             const uint2 within [[thread_position_in_grid]],
                             const uint lane [[thread_index_in_simdgroup]],
                             const uint lanes [[threads_per_simdgroup]]) {
    const uint2 position = grid_position(within, origin);
    const float own = metal::abs(radii.read(position).r);
    const float near = metal::max(0.0F, -extremes.read(uint2(0, 0)).r);
    const int2 reach = int2(metal::ceil(metal::min(metal::max(own, near), parameters.cap) * parameters.iris.circumradius * float2(1.0F / parameters.iris.squeeze, 1.0F)));
    const int2 bound = metal::simd_max(reach);
    const int span = 2 * bound.x + 1;
    const uint mask = metal::simd_sum(1U) == lanes ? lanes - 1U : 0U;
    const auto outline = iris_outline(parameters.iris);
    const auto tap = iris_tap(parameters.iris, parameters.fringe);
    const auto done = [&](const metal::float2x4 held) { return metal::any(held[1] > 0.0F) ? held[0] / metal::max(held[1], float4(FLT_MIN)) : clamped(source, int2(position)); };
    const auto gathered = [&](const auto& self, const int2 at, const float2 table, const metal::float2x4 held) -> float4 {
        const int index = (at.y + bound.y) * span + at.x + bound.x;
        const ushort slot = ushort(uint(index) & mask);
        const int probe = index + int(lane & mask);
        const float2 entry = slot == 0 ? outline(-float2(int2(probe % span, probe / span) - bound)) : table;
        const float2 shape = mask == 0U ? entry : metal::simd_broadcast(entry, slot);
        const int2 tapped = int2(position) + at;
        const float4 weights = metal::all(metal::abs(at) <= reach) ? tap(shape, metal::abs(metal::min(clamped(radii, tapped).r, own))) : float4(0.0F);
        const metal::float2x4 next =
            metal::float2x4(metal::any(weights > 0.0F) ? metal::select(held[0], metal::fma(weights, clamped(source, tapped), held[0]), weights > 0.0F) : held[0], held[1] + weights);
        return metal::all(at == bound) ? done(next) : self(self, metal::select(at + int2(1, 0), int2(-bound.x, at.y + 1), bool2(at.x == bound.x)), entry, next);
    };
    output.write(metal::all(bound >= 0) ? gathered(gathered, -bound, float2(0.0F), metal::float2x4(0.0F)) : done(metal::float2x4(0.0F)), position);
}

[[kernel]] void spread_bokeh(Write output [[texture(0)]], constant rasm_metal_spread_bokeh_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 outline = iris_outline(parameters.iris)(float2(int2(position) - int2(uint2(output.get_width(), output.get_height())) / 2));
    const auto tap = iris_tap(parameters.iris, parameters.fringe);
    output.write([&](const auto... lane) { return float4(tap(outline, parameters.radii[lane])[lane]...); }(0, 1, 2, 3), position);
}
