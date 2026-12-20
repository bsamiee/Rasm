#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/optics/bloom.h"
#include "graphics/imaging/optics/bokeh.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto diopters(const float distance) -> float { return surface_depth(distance) ? 1.0F / distance : distance >= depth_background_limit ? 0.0F : NAN; }

inline auto focus_radius(const float value) -> float { return metal::isfinite(value) ? value : 0.0F; }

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
    const float signed_radius = focus_radius(radius.read(position).r);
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
    const float own = focus_radius(radii.read(position).r);
    const float closest = focus_radius(extremes.read(uint2(0U)).r);
    const float radius = metal::min(metal::max(metal::abs(own), -closest), parameters.cap);
    const float4 scale = float4(parameters.channel_scale);
    const float extent = radius * metal::max(metal::max3(scale.x, scale.y, scale.z), scale.w) * parameters.iris.circumradius;
    const float stretch = 1.0F / parameters.iris.squeeze;
    const float2 frame = float2(texture_extent(output));
    const float2 radial = 2.0F * pixel_offset(position, frame) / metal::length(frame);
    const bool circular = parameters.iris.squeeze == 1.0F && iris_circular(parameters.iris);
    const bool swirled = parameters.swirl != 0.0F && !circular;
    const metal::float2x2 twist = swirled ? rotation(-parameters.swirl * metal::length_squared(radial)) : metal::float2x2(1.0F);
    const float2 axes = swirled ? float2(metal::length(twist[0] * float2(stretch, 1.0F)), metal::length(twist[1] * float2(stretch, 1.0F))) : float2(stretch, 1.0F);
    const int2 reach = metal::max(int2(metal::ceil(extent * axes + 0.5F)) - 1, int2(0));
    const int2 bound = metal::simd_max(reach);
    const auto gather = [&] {
        const uint2 span = uint2(2 * bound + 1);
        const uint mask = metal::simd_sum(1U) == lanes ? lanes - 1U : 0U;
        const auto vignette = iris_cat_eye(parameters.iris, parameters.cat_eye * (swirled ? twist * radial : radial));
        const auto outline = iris_outline(parameters.iris);
        const float fringe = metal::clamp(parameters.fringe, -1.0F, 1.0F);
        const auto weights_at = iris_weights(parameters.iris, fringe);
        const float own_radius = metal::min(metal::abs(own), parameters.cap);
        const float3 chromatic = iris_radii(1.0F, fringe);
        const float4 core = iris_pixel(parameters.iris, chromatic, own_radius * scale, float2(0.0F));
        const bool guided = !metal::is_null_texture(parameters.depth);
        const auto border = parameters.border == metal_wrap_mode_code_black ? metal_wrap_mode_code_clamp : parameters.border;
        const auto guide = [&](const metal_table_texture texture, const int2 tap_at) {
            return border == metal_wrap_mode_code_clamp ? clamped(texture, tap_at).r : texel(texture, tap_at, border, border).r;
        };
        const float center_diopter = guided ? diopters(parameters.depth.read(position).r) : 0.0F;
        const float area = metal::simd_broadcast_first(metal::simd_is_first() ? iris_area(parameters.iris) : 0.0F);
        const float4 pupil = float4(chromatic, metal::sqrt(metal::length_squared(chromatic) / 3.0F));
        const float highlight = metal::exp2(parameters.highlights) - 1.0F;
        const auto profile = [&](const float2 offset) {
            const auto footprint = [&] {
                const float2 squeeze(parameters.iris.squeeze, 1.0F);
                const float2 normal = safe_normalize(offset * squeeze) * squeeze;
                const float2 projected = normal * twist;
                return metal::abs(projected.x) + metal::abs(projected.y);
            };
            return float3(outline(offset), circular ? 1.0F : footprint());
        };
        const auto total = fold_grid(span, metal::float3x4(0.0F), [&](const uint2 tap_at, const metal::float3x4 state) {
            const int2 at = int2(tap_at) - bound;
            const ushort slot = ushort((tap_at.y * span.x + tap_at.x) & mask);
            const uint probe = tap_at.x + (lane & mask);
            const auto projected = [&] { return profile(float2(bound) - float2(uint2(probe % span.x, tap_at.y + probe / span.x))); };
            const float3 entry = !swirled && slot == 0 ? projected() : state[2].xyz;
            const float3 shape = !swirled && mask != 0U ? metal::simd_broadcast(entry, slot) : entry;
            const int2 tapped = int2(position) + at;
            const bool center = metal::all(at == 0);
            const auto incoming = [&]() __attribute__((always_inline)) {
                const float sample = center ? own : focus_radius(guide(radii, tapped));
                const float sample_diopter = guided && !center ? diopters(guide(parameters.depth, tapped)) : center_diopter;
                const bool known = guided && metal::isfinite(center_diopter) && metal::isfinite(sample_diopter);
                const bool behind = known && sample_diopter < center_diopter * (1.0F - 1e-4F);
                const bool blocked = sample >= 0.0F && (known ? behind && own <= 0.0F : own < 0.0F);
                const float effective = behind ? metal::min(metal::abs(sample), own_radius) : metal::abs(sample);
                const auto covered = [&] {
                    const float4 spreads = metal::min(effective, parameters.cap) * scale;
                    const float2 offset = swirled ? twist * -float2(at) : -float2(at);
                    const auto covered_pixel = [&] {
                        const float3 pupil_sample = swirled ? profile(offset) : shape;
                        const float4 rgb = weights_at(pupil_sample.xy, spreads.rgb, pupil_sample.z);
                        return metal::all(spreads.rgb == spreads.a) ? rgb : float4(rgb.rgb, weights_at(pupil_sample.xy, spreads.a, pupil_sample.z).a);
                    };
                    const float4 weight = center ? core : covered_pixel();
                    const float4 channel_radii = spreads * pupil;
                    const float4 clipped = parameters.cat_eye > 0.0F ? weight * vignette(offset, channel_radii) : weight;
                    return clipped / metal::max(area * channel_radii * channel_radii, float4(1.0F));
                };
                return !blocked && (center || effective > 0.0F) ? covered() : float4(0.0F);
            };
            const float4 weights = metal::all(metal::abs(at) <= reach) ? incoming() : float4(0.0F);
            const auto accumulate = [&]() __attribute__((always_inline)) {
                const float4 color = texel(source, tapped, parameters.border, parameters.border);
                const float peak = metal::max3(color.r, color.g, color.b);
                const float gain = highlight == 0.0F ? 1.0F : 1.0F + highlight * metal::smoothstep(0.25F, 1.0F, safe_div(peak, color.a, peak));
                const float4 weighted = weights * float4(float3(gain), 1.0F);
                const float4 sum = metal::select(state[0], metal::fma(weighted, color, state[0]), weights > 0.0F);
                return metal::float2x4(sum, state[1] + weighted);
            };
            const metal::float2x4 next = metal::any(weights > 0.0F) ? accumulate() : metal::float2x4(state[0], state[1]);
            return metal::float3x4(next[0], next[1], float4(entry, 0.0F));
        });
        return metal::all(total[1] > 0.0F) ? total[0] / total[1] : safe_div(total[0], total[1], source.read(position));
    };
    output.write(metal::any(bound > 0) ? gather() : source.read(position), position);
}

[[kernel]] void spread_bokeh(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_spread_bokeh_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 offset = int2(position) - spread_center(int2(texture_extent(output)));
    const float3 chromatic = iris_radii(1.0F, metal::clamp(parameters.fringe, -1.0F, 1.0F));
    output.write(iris_pixel(parameters.iris, chromatic, float4(parameters.radii), float2(offset)), position);
}

namespace {

template <typename Depth, typename Store>
inline auto reduce_bokeh(const metal::texture2d<float, metal::access::write> output,
    const metal::texture2d<float, metal::access::write> reduced_radius,
    const metal::texture2d<float, metal::access::read> source,
    const metal::texture2d<float, metal::access::read> radius,
    const Depth depth,
    const Store store) -> void {
    const uint2 position = grid_position();
    const float2 size = float2(texture_extent(source));
    const float2 scale = size / float2(texture_extent(output));
    const float2 low = float2(position) * scale;
    const float2 high = metal::min(float2(position + 1U) * scale, size);
    const uint2 first = uint2(metal::floor(low));
    const uint2 count = uint2(metal::ceil(high)) - first;
    const float focus = fold_grid(count, FLT_MAX, [&](const uint2 offset, const float held) {
        const float value = focus_radius(radius.read(first + offset).r);
        return metal::abs(value) < metal::abs(held) || (value == -held && value < held) ? value : held;
    });
    const auto sums = fold_grid(count, metal::float2x4(0.0F), [&](const uint2 offset, const metal::float2x4 held) {
        const uint2 at = first + offset;
        const float2 overlap = metal::min(float2(at + 1U), high) - metal::max(float2(at), low);
        const float value = focus_radius(radius.read(at).r);
        const float delta = value - focus;
        const float weight = overlap.x * overlap.y / metal::fma(delta, delta, 1.0F);
        const float guide = depth(at);
        const float2 inverse = metal::isfinite(guide) ? float2(guide, 1.0F) : float2(0.0F);
        return metal::float2x4(metal::fma(float4(weight), source.read(at), held[0]), metal::fma(float4(weight), float4(value, 1.0F, inverse), held[1]));
    });
    const float4 sums_radius = sums[1];
    output.write(sums[0] / sums_radius.y, position);
    reduced_radius.write(float4(sums_radius.x / (sums_radius.y * scale.y)), position);
    store(position, sums_radius.zw);
}

}

[[kernel]] void bokeh_reduce(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> reduced_radius [[texture(1)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]],
    metal::texture2d<float, metal::access::read> radius [[texture(3)]]) {
    reduce_bokeh(output, reduced_radius, source, radius, [](const uint2) { return 0.0F; }, [](const uint2, const float2) {});
}

[[kernel]] void bokeh_reduce_guided(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> reduced_radius [[texture(1)]],
    metal::texture2d<float, metal::access::write> reduced_depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    metal::texture2d<float, metal::access::read> radius [[texture(4)]],
    metal::texture2d<float, metal::access::read> depth [[texture(5)]]) {
    reduce_bokeh(
        output,
        reduced_radius,
        source,
        radius,
        [&](const uint2 at) { return diopters(depth.read(at).r); },
        [&](const uint2 at, const float2 inverse) {
            reduced_depth.write(float4(inverse.x > 0.0F ? inverse.y / inverse.x : inverse.y > 0.0F ? INFINITY : NAN), at);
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
