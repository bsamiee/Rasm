#include <metal_stdlib>

#include "graphics/imaging/optics/bokeh.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Profile>
[[gnu::always_inline]] inline auto aperture(const Profile profile, const float2 shape, const float4 radii) -> float4 {
    return metal::all(radii == radii.x) ? profile(shape, radii.x) : [&](const auto... lane) __attribute__((always_inline)) { return float4(profile(shape, radii[lane])[lane]...); }(0, 1, 2, 3);
}

inline auto diopters(const metal_table_texture depth, const int2 at) -> float {
    const float distance = clamped(depth, at).r;
    return distance > 0.0F ? 1.0F / distance : 0.0F;
}

inline auto depth_plane(const metal_table_texture depth, const int2 position) -> float3 {
    const float center = diopters(depth, position);
    const auto slope = [&](const int2 axis) __attribute__((always_inline)) {
        const float forward = diopters(depth, position + axis) - center;
        const float backward = center - diopters(depth, position - axis);
        return (forward > 0.0F) == (backward > 0.0F) ? metal::copysign(metal::min(metal::abs(forward), metal::abs(backward)), forward) : 0.0F;
    };
    return float3(slope(int2(1, 0)), slope(int2(0, 1)), center);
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
    const float stretch = 1.0F / parameters.iris.squeeze;
    const bool turned = parameters.swirl != 0.0F && parameters.iris.squeeze != 1.0F;
    const float2 axes = turned ? float2(metal::max(stretch, 1.0F)) : float2(stretch, 1.0F);
    const int2 reach = extent > 0.0F ? metal::max(int2(metal::ceil((extent + 0.5F) * axes)) - 1, int2(0)) : int2(0);
    const int2 bound = metal::simd_max(reach);
    const auto gather = [&] {
        const int span = 2 * bound.x + 1;
        const bool swirled = parameters.swirl != 0.0F;
        const uint mask = metal::simd_sum(1U) == lanes ? lanes - 1U : 0U;
        const float2 frame = float2(texture_extent(output));
        const float2 radial = (2.0F * float2(position) + 1.0F - frame) / metal::length(frame);
        const metal::float2x2 twist = rotation(-parameters.swirl * metal::length_squared(radial));
        const auto vignette = iris_cat_eye(parameters.iris, parameters.cat_eye * radial);
        const auto outline = iris_outline(parameters.iris);
        const auto weights_at = iris_weights(parameters.iris, parameters.fringe);
        const auto tap = [&](const float2 shape, const float spread) __attribute__((always_inline)) { return weights_at(shape, spread, 1.0F); };
        const float4 core = aperture(iris_tap(parameters.iris, parameters.fringe), float2(0.0F), metal::min(metal::abs(own), parameters.cap) * scale);
        const bool guided = !metal::is_null_texture(parameters.depth);
        const float3 plane = guided ? depth_plane(parameters.depth, int2(position)) : float3(0.0F);
        const float front = plane.z - 0.5F * (metal::abs(plane.x) + metal::abs(plane.y));
        const float area = M_PI_F * (1.0F - parameters.iris.obstruction * parameters.iris.obstruction) * stretch;
        const float highlight = metal::exp2(parameters.highlights) - 1.0F;
        const auto done = [&](const metal::float2x4 held) {
            const float4 average = held[0] / metal::max(held[1], float4(FLT_MIN));
            return metal::all(held[1] > 0.0F) ? average : metal::select(source.read(position), average, held[1] > 0.0F);
        };
        const auto swept = [&](const auto& self, const int2 at, const float2 table, const metal::float2x4 held) -> float4 {
            const int index = (at.y + bound.y) * span + at.x + bound.x;
            const ushort slot = ushort(uint(index) & mask);
            const int probe = index + int(lane & mask);
            const float2 entry = !swirled && slot == 0 ? outline(-float2(int2(probe % span, probe / span) - bound)) : table;
            const float2 shape = !swirled && mask != 0U ? metal::simd_broadcast(entry, slot) : entry;
            const int2 tapped = int2(position) + at;
            const bool center = metal::all(at == 0);
            const auto incoming = [&]() __attribute__((always_inline)) {
                const float sample = center ? own : clamped(radii, tapped).r;
                const auto covered = [&] {
                    const float4 spreads = metal::min(metal::abs(sample), parameters.cap) * scale;
                    const float2 offset = swirled ? twist * -float2(at) : -float2(at);
                    const float4 weight = center ? core : aperture(tap, swirled ? outline(offset) : shape, spreads);
                    const float4 clipped = parameters.cat_eye > 0.0F ? weight * vignette(offset, spreads) : weight;
                    return clipped / metal::max(area * spreads * spreads, float4(1.0F));
                };
                return guided || center || !(own < 0.0F && sample >= 0.0F) ? covered() : float4(0.0F);
            };
            const float4 weights = metal::all(metal::abs(at) <= reach) ? incoming() : float4(0.0F);
            const auto visible = [&] {
                const float error = FLT_EPSILON * plane.z * (1.0F + float(metal::abs(at.x) + metal::abs(at.y)));
                return diopters(parameters.depth, tapped) >= front + metal::dot(plane.xy, float2(at)) - error;
            };
            const auto accumulate = [&]() __attribute__((always_inline)) {
                const float4 color = clamped(source, tapped);
                const float peak = metal::max3(color.r, color.g, color.b);
                const float gain = highlight == 0.0F ? 1.0F : 1.0F + highlight * metal::saturate(safe_div(peak, color.a));
                const float4 weighted = weights * float4(float3(gain), 1.0F);
                const float4 sum = metal::select(held[0], metal::fma(weighted, color, held[0]), weights > 0.0F);
                return metal::float2x4(sum, held[1] + weighted);
            };
            const metal::float2x4 next = metal::any(weights > 0.0F) && (!guided || center || visible()) ? accumulate() : held;
            return metal::all(at == bound) ? done(next) : self(self, metal::select(at + int2(1, 0), int2(-bound.x, at.y + 1), bool2(at.x == bound.x)), entry, next);
        };
        return swept(swept, -bound, float2(0.0F), metal::float2x4(0.0F));
    };
    output.write(metal::any(bound > 0) ? gather() : source.read(position), position);
}

[[kernel]] void spread_bokeh(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_spread_bokeh_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int2 offset = int2(position) - int2(texture_extent(output)) / 2;
    const float2 shape = iris_outline(parameters.iris)(float2(offset));
    output.write(aperture(iris_tap(parameters.iris, parameters.fringe), shape, float4(parameters.radii)), position);
}
