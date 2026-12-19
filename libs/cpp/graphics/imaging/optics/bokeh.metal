#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/optics/bokeh.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Profile>
[[gnu::always_inline]] inline auto aperture(const Profile profile, const float2 shape, const float4 radii) -> float4 {
    return metal::all(radii == radii.x) ? profile(shape, radii.x) : [&](const auto... lane) __attribute__((always_inline)) { return float4(profile(shape, radii[lane])[lane]...); }(0, 1, 2, 3);
}

inline auto diopters(const float distance) -> float { return surface_depth(distance) ? 1.0F / distance : 0.0F; }

inline auto footprint(const metal::texture2d<float, metal::access::read> image, const int2 at) -> metal::array<float4, 4> {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto [upper_left, upper_right] = image.block_read<2, 1>(edge, at);
    const auto [lower_left, lower_right] = image.block_read<2, 1>(edge, at, int2(0, 1));
    return {{upper_left, upper_right, lower_left, lower_right}};
}

}

[[stitchable]] auto bokeh_depth(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const Bokeh_depth_parameters parameters = parameters_of<Bokeh_depth_parameters>(step);
    const float2 uv = (float2(position) + 0.5F) / float2(extent);
    const float scale = varied(parameters.radius_scale, uv);
    const float relative = surface_depth(color.r) ? ((color.r - parameters.focus_distance) - parameters.focus_distance_residual) / color.r : color.r >= depth_background_limit ? 1.0F : 0.0F;
    return float4(float3(scale == 0.0F ? 0.0F : metal::clamp(scale * relative, -parameters.cap, parameters.cap)), 1.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bokeh_magnitude(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> radius [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(float4(metal::abs(radius.read(position).r)), position);
}

[[kernel]] void bokeh_radii(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> radius [[texture(1)]],
    metal::texture2d<float, metal::access::read> blurred [[texture(2)]]) {
    const uint2 position = grid_position();
    const float signed_radius = radius.read(position).r;
    output.write(float4(metal::copysign(metal::min(metal::abs(signed_radius), blurred.read(position).r), signed_radius)), position);
}

[[kernel]] void bokeh_gather(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> radii [[texture(2)]],
    metal::texture2d<float, metal::access::read> extremes [[texture(3)]],
    constant metal_bokeh_gather_parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]]) {
    const uint2 position = grid_position(origin);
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
        const auto border = parameters.border == metal_wrap_mode_code_black ? metal_wrap_mode_code_clamp : parameters.border;
        const auto guide = [&](const metal_table_texture texture, const int2 tap_at) {
            return border == metal_wrap_mode_code_clamp ? clamped(texture, tap_at).r : texel(texture, tap_at, border, border).r;
        };
        const float center_diopter = guided ? diopters(parameters.depth.read(position).r) : 0.0F;
        const float own_radius = metal::min(metal::abs(own), parameters.cap);
        const float area = M_PI_F * (1.0F - parameters.iris.obstruction * parameters.iris.obstruction) * stretch;
        const float highlight = metal::exp2(parameters.highlights) - 1.0F;
        const auto done = [&](const metal::float2x4 held) {
            const float4 average = held[0] / metal::max(held[1], float4(FLT_MIN));
            return metal::all(held[1] > 0.0F) ? average : metal::select(source.read(position), average, held[1] > 0.0F);
        };
        const auto swept = [&](const uint row, const uint column, const metal::float3x4 state) {
            const int2 at = int2(uint2(column, row)) - bound;
            const ushort slot = ushort((row * uint(span) + column) & mask);
            const uint probe = column + (lane & mask);
            const auto projected = [&] { return outline(float2(bound) - float2(uint2(probe % uint(span), row + probe / uint(span)))); };
            const float2 entry = !swirled && slot == 0 ? projected() : state[2].xy;
            const float2 shape = !swirled && mask != 0U ? metal::simd_broadcast(entry, slot) : entry;
            const int2 tapped = int2(position) + at;
            const bool center = metal::all(at == 0);
            const auto incoming = [&]() __attribute__((always_inline)) {
                const float sample = center ? own : guide(radii, tapped);
                const bool behind = guided && !center && diopters(guide(parameters.depth, tapped)) < center_diopter * (1.0F - 1e-4F);
                const bool blocked = behind ? own <= 0.0F && sample >= 0.0F : !guided && !center && own < 0.0F && sample >= 0.0F;
                const float effective = behind ? metal::min(metal::abs(sample), own_radius) : metal::abs(sample);
                const auto covered = [&] {
                    const float4 spreads = metal::min(effective, parameters.cap) * scale;
                    const float2 offset = swirled ? twist * -float2(at) : -float2(at);
                    const float4 weight = center ? core : aperture(tap, swirled ? outline(offset) : shape, spreads);
                    const float4 clipped = parameters.cat_eye > 0.0F ? weight * vignette(offset, spreads) : weight;
                    return clipped / metal::max(area * spreads * spreads, float4(1.0F));
                };
                return !blocked && (center || effective > 0.0F) ? covered() : float4(0.0F);
            };
            const float4 weights = metal::all(metal::abs(at) <= reach) ? incoming() : float4(0.0F);
            const auto accumulate = [&]() __attribute__((always_inline)) {
                const float4 color = texel(source, tapped, parameters.border, parameters.border);
                const float peak = metal::max3(color.r, color.g, color.b);
                const float gain = highlight == 0.0F ? 1.0F : 1.0F + highlight * metal::smoothstep(0.25F, 1.0F, safe_div(peak, color.a));
                const float4 weighted = weights * float4(float3(gain), 1.0F);
                const float4 sum = metal::select(state[0], metal::fma(weighted, color, state[0]), weights > 0.0F);
                return metal::float2x4(sum, state[1] + weighted);
            };
            const metal::float2x4 next = metal::any(weights > 0.0F) ? accumulate() : metal::float2x4(state[0], state[1]);
            return metal::float3x4(next[0], next[1], float4(entry, 0.0F, 0.0F));
        };
        const auto total = fold(0U, uint(2 * bound.y + 1), 1U, metal::float3x4(0.0F), [&](const uint row, const metal::float3x4 held) {
            return fold(0U, uint(span), 1U, held, [&](const uint column, const metal::float3x4 state) { return swept(row, column, state); });
        });
        return done(metal::float2x4(total[0], total[1]));
    };
    output.write(metal::any(bound > 0) ? gather() : source.read(position), position);
}

[[kernel]] void spread_bokeh(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_spread_bokeh_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 offset = int2(position) - int2(texture_extent(output)) / 2;
    const float2 shape = iris_outline(parameters.iris)(float2(offset));
    output.write(aperture(iris_tap(parameters.iris, parameters.fringe), shape, float4(parameters.radii)), position);
}

namespace {

template <typename Guide>
inline auto reduce_bokeh(const metal::texture2d<float, metal::access::write> output,
    const metal::texture2d<float, metal::access::write> reduced_radius,
    const metal::texture2d<float, metal::access::read> source,
    const metal::texture2d<float, metal::access::read> radius,
    const uint2 position,
    const Guide guide) -> void {
    const float2 size = float2(texture_extent(source));
    const float2 extent = float2(texture_extent(output));
    const float2 at = (float2(position) + 0.5F) * size / extent - 0.5F;
    const int2 base = int2(metal::floor(at));
    const float2 part = metal::fract(at);
    const auto circles = footprint(radius, base);
    const float4 radii(circles[0].r, circles[1].r, circles[2].r, circles[3].r);
    const float4 area = float4(1.0F - part.x, part.x, 1.0F - part.x, part.x) * float4(1.0F - part.y, 1.0F - part.y, part.y, part.y);
    const float4 candidates = metal::select(float4(FLT_MAX), radii, area > 0.0F);
    const auto sharper = [](const float a, const float b) -> float {
        const float abs_a = metal::abs(a);
        const float abs_b = metal::abs(b);
        return abs_a < abs_b || (abs_a == abs_b && a < b) ? a : b;
    };
    const float focus = sharper(sharper(candidates.x, candidates.y), sharper(candidates.z, candidates.w));
    const float4 separation = radii - focus;
    const float4 chosen = area / (1.0F + separation * separation);
    const float4 weights = chosen / metal::dot(chosen, float4(1.0F));
    const auto taps = footprint(source, base);
    output.write(weights.x * taps[0] + weights.y * taps[1] + weights.z * taps[2] + weights.w * taps[3], position);
    reduced_radius.write(float4(metal::dot(radii, weights) * (extent.y / size.y)), position);
    guide(base, weights);
}

}

[[kernel]] void bokeh_reduce(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> reduced_radius [[texture(1)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]],
    metal::texture2d<float, metal::access::read> radius [[texture(3)]]) {
    const uint2 position = grid_position();
    reduce_bokeh(output, reduced_radius, source, radius, position, [](const int2, const float4) {});
}

[[kernel]] void bokeh_reduce_guided(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> reduced_radius [[texture(1)]],
    metal::texture2d<float, metal::access::write> reduced_depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    metal::texture2d<float, metal::access::read> radius [[texture(4)]],
    metal::texture2d<float, metal::access::read> depth [[texture(5)]]) {
    const uint2 position = grid_position();
    reduce_bokeh(output, reduced_radius, source, radius, position, [&](const int2 base, const float4 weights) {
        const auto taps = footprint(depth, base);
        const float4 inverse_depth(diopters(taps[0].r), diopters(taps[1].r), diopters(taps[2].r), diopters(taps[3].r));
        const float averaged = metal::dot(inverse_depth, weights);
        reduced_depth.write(float4(averaged > 0.0F ? 1.0F / averaged : INFINITY), position);
    });
}

[[kernel]] void bokeh_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> radius [[texture(2)]],
    metal::texture2d<float, metal::access::sample> fine [[texture(3)]],
    metal::texture2d<float, metal::access::sample> wide [[texture(4)]],
    constant float4& channel_scale [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 size = float2(texture_extent(output));
    const float2 uv = (float2(position) + 0.5F) / size;
    const float4 spread = metal::abs(radius.read(position).r) * channel_scale / size.y;
    const float4 footprint = spread * float(fine.get_height());
    const float4 focus = metal::fast::exp2(-4.0F * footprint * footprint);
    const auto resolved = [&] {
        const float4 broad = fine.get_height() == wide.get_height() ? float4(1.0F) : metal::smoothstep(float4(1.5F), float4(2.5F), spread * float(wide.get_height()));
        const float4 fine_sample = metal::any(focus < 1.0F && broad < 1.0F) ? cubic_bspline(fine, uv) : float4(0.0F);
        const float4 wide_sample = metal::any(focus < 1.0F && broad > 0.0F) ? cubic_bspline(wide, uv) : float4(0.0F);
        const float4 filtered = metal::mix(fine_sample, wide_sample, broad);
        return metal::any(focus > 0.0F) ? metal::mix(filtered, source.read(position), focus) : filtered;
    };
    output.write(metal::any(focus < 1.0F) ? resolved() : source.read(position), position);
}
