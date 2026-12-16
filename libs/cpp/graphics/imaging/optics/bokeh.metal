#include <metal_stdlib>

#include "graphics/imaging/optics/bokeh.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto aperture(const metal_iris_parameters iris, const float fringe) {
    return [profile = iris_tap(iris, fringe)](const float2 shape, const float4 radii) __attribute__((always_inline)) {
        return metal::all(radii == radii.x) ? profile(shape, radii.x) : [&](const auto... lane) { return float4(profile(shape, radii[lane])[lane]...); }(0, 1, 2, 3);
    };
}

}

[[stitchable]] auto bokeh_depth(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const Bokeh_depth_parameters parameters = parameters_of<Bokeh_depth_parameters>(step);
    const float2 uv = (float2(position) + 0.5F) / float2(extent);
    const float scale = varied(parameters.radius_scale, uv);
    const float relative = metal::isinf(color.r) ? 1.0F : ((color.r - parameters.focus_distance) - parameters.focus_distance_residual) / color.r;
    return float4(float3(scale == 0.0F ? 0.0F : metal::clamp(scale * relative, -parameters.cap, parameters.cap)), 1.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bokeh_magnitude(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> radius [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(float4(metal::abs(radius.read(position).r)), position);
}

[[kernel]] void bokeh_radii(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> radius [[texture(1)]],
    metal::texture2d<float, metal::access::read> blurred [[texture(2)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float signed_radius = radius.read(position).r;
    output.write(float4(metal::copysign(metal::min(metal::abs(signed_radius), blurred.read(position).r), signed_radius)), position);
}

[[kernel]] void bokeh_gather(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> radii [[texture(2)]],
    metal::texture2d<float, metal::access::read> extremes [[texture(3)]],
    constant metal_bokeh_gather_parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]]) {
    const uint2 position = grid_position(within, origin);
    const float own = radii.read(position).r;
    const float closest = extremes.read(uint2(0U)).r;
    const float radius = metal::min(metal::max(metal::abs(own), -closest), parameters.cap);
    const float4 scale = float4(parameters.channel_scale);
    const float widest = metal::max(metal::max(scale.x, scale.y), metal::max(scale.z, scale.w));
    const float extent = radius * widest * parameters.iris.circumradius;
    const float2 axes = float2(1.0F / parameters.iris.squeeze, 1.0F);
    const int2 reach = extent > 0.0F ? metal::max(int2(metal::ceil((extent + 0.5F) * axes)) - 1, int2(0)) : int2(0);
    const int2 bound = metal::simd_max(reach);
    const int span = 2 * bound.x + 1;
    const uint mask = metal::simd_sum(1U) == lanes ? lanes - 1U : 0U;
    const auto outline = iris_outline(parameters.iris);
    const auto tap = aperture(parameters.iris, parameters.fringe);
    const auto done = [&](const metal::float2x4 held) {
        const float4 average = held[0] / metal::max(held[1], float4(FLT_MIN));
        return metal::all(held[1] > 0.0F) ? average : metal::select(source.read(position), average, held[1] > 0.0F);
    };
    const auto gathered = [&](const auto& self, const int2 at, const float2 table, const metal::float2x4 held) -> float4 {
        const int index = (at.y + bound.y) * span + at.x + bound.x;
        const ushort slot = ushort(uint(index) & mask);
        const int probe = index + int(lane & mask);
        const float2 entry = slot == 0 ? outline(-float2(int2(probe % span, probe / span) - bound)) : table;
        const float2 shape = mask == 0U ? entry : metal::simd_broadcast(entry, slot);
        const int2 tapped = int2(position) + at;
        const auto incoming = [&]() __attribute__((always_inline)) {
            const float sample = metal::all(at == 0) ? own : clamped(radii, tapped).r;
            const bool occluded = own < 0.0F && sample >= 0.0F;
            const float spread = metal::min(metal::abs(sample), parameters.cap);
            return occluded ? float4(0.0F) : tap(shape, spread * scale);
        };
        const float4 weights = metal::all(metal::abs(at) <= reach) ? incoming() : float4(0.0F);
        const metal::float2x4 next =
            metal::float2x4(metal::any(weights > 0.0F) ? metal::select(held[0], metal::fma(weights, clamped(source, tapped), held[0]), weights > 0.0F) : held[0], held[1] + weights);
        return metal::all(at == bound) ? done(next) : self(self, metal::select(at + int2(1, 0), int2(-bound.x, at.y + 1), bool2(at.x == bound.x)), entry, next);
    };
    output.write(metal::any(bound > 0) ? gathered(gathered, -bound, float2(0.0F), metal::float2x4(0.0F)) : source.read(position), position);
}

[[kernel]] void spread_bokeh(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_spread_bokeh_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int2 offset = int2(position) - int2(texture_extent(output)) / 2;
    const float2 shape = iris_outline(parameters.iris)(float2(offset));
    output.write(aperture(parameters.iris, parameters.fringe)(shape, float4(parameters.radii)), position);
}
