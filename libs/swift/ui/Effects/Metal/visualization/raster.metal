#include <metal_stdlib>

#include "comparison.h"
#include "graphics/effects/visualization.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/lines.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "visualization.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Streamline {
    float2 at;
    float2 heading;
    float2 sum;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto output_place(const uint2 pixel, const float2 extent) -> float2 { return shading::sample_position(pixel) / extent; }

static inline auto present_mean(const metal::texture2d<float, metal::access::read> field, const float2 at) -> float {
    const int2 corner = int2(metal::floor(at));
    const auto [upper_left, upper_right] = clamped_pair<2, 1>(field, corner);
    const auto [lower_left, lower_right] = clamped_pair<2, 1>(field, corner, int2(0, 1));
    const float4 values(upper_left.r, upper_right.r, lower_left.r, lower_right.r);
    const bool4 held = metal::isfinite(values);
    const float2 share = metal::fract(at);
    const float4 across(1.0F - share.x, share.x, 1.0F - share.x, share.x);
    const float4 weights = metal::select(float4(0.0F), across * float4(float2(1.0F - share.y), float2(share.y)), held);
    return metal::dot(metal::select(float4(0.0F), values, held), weights) / metal::dot(weights, float4(1.0F));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [COMPARISON]

[[kernel]] void image_oklab(
    const metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::read> source [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    output.write(oklab_premultiplied(source.read(gid), metal_display_encoding_linear_srgb), gid);
}

[[kernel]] void image_compare(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> first [[texture(1)]],
    const metal::texture2d<float> second [[texture(2)]],
    constant shader_image_comparison& record [[buffer(0)]],
    constant float4* const colors [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
    const Comparison comparison{record};
    const float2 extent = float2(texture_extent(output));
    const float2 at = output_place(gid, extent);
    const float2 other = comparison.aligned(at);
    const auto tapped = [&](const metal::texture2d<float> picture, const float2 center) {
        return [=, texel = 1.0F / float2(texture_extent(picture))](const float2 shift) { return picture.sample(lookup, center + shift * texel); };
    };
    const auto divided = [&] { return metal::mix(first.sample(lookup, at), second.sample(lookup, other), comparison.behind(at, 1.0F / extent)); };
    const auto compared = [&] { return premultiply(ramp_sample(colors, 0U, record.colors, 0.0F, comparison.level(tapped(first, at), tapped(second, other)))); };
    output.write(record.mode == shader_comparison_mode_split ? divided() : compared(), gid);
}

// --- [CELLS]

[[kernel]] void heat_cells(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> field [[texture(1)]],
    constant shader_heat_cells& record [[buffer(0)]],
    constant float4* const colors [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 pixel = shading::sample_position(gid);
    const float2 pitch = float2(texture_extent(output)) / float2(texture_extent(field));
    const float2 at = pixel / pitch;
    const float2 half_cell = 0.5F * (pitch - record.gap);
    const float coverage = metal::all(half_cell > 0.0F) ? Shape_contour::of(rounded_box(half_cell, corner_extent(half_cell, record.corner_radius)), (metal::fract(at) - 0.5F) * pitch).area() : 0.0F;
    const auto tile = [&] {
        const float raw = clamped(field, int2(at)).r;
        const auto hatched = [&] {
            const float2 across = bearing(record.hatch_angle);
            const float width = metal::min(record.hatch_width / record.hatch_pitch, 1.0F);
            const float place = metal::dot(pixel, across) / record.hatch_pitch - record.hatch_phase;
            return metal::mix(record.missing, record.hatch, shading::periodic_area(0.5F * (1.0F - width), width, place, (metal::abs(across.x) + metal::abs(across.y)) / record.hatch_pitch));
        };
        const auto colored = [&] {
            const float value = record.smoothing > 0.0F ? metal::mix(raw, present_mean(field, at - 0.5F), record.smoothing) : raw;
            const float progress = metal::saturate((value - record.domain.x) / record.domain.y);
            const float steps = float(metal::subsat(record.levels, 1U));
            return ramp_sample(colors, 0U, record.colors, 0.0F, steps > 0.0F ? metal::floor(progress * steps) / steps : progress);
        };
        return premultiply(metal::isfinite(raw) ? colored() : hatched(), coverage);
    };
    output.write(coverage > 0.0F ? tile() : float4(0.0F), gid);
}

// --- [TERRAIN]

[[kernel]] void hillshade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> heights [[texture(1)]],
    constant shader_hillshade& record [[buffer(0)]],
    constant float4* const colors [[buffer(1)]],
    constant shader_terrain_light* const lights [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const int2 extent = int2(texture_extent(heights));
    const int2 at = int2(output_place(gid, float2(texture_extent(output))) * float2(extent));
    const float center = clamped(heights, at).x;
    const auto change = [&](const int2 step) {
        const float beyond = clamped(heights, at, step).x;
        return metal::all(at + step >= 0 && at + step < extent) && metal::isfinite(beyond) ? float2(beyond - center, 1.0F) : float2(0.0F);
    };
    const auto rising = [&](const int2 step) {
        const float2 after = change(step);
        const float2 before = change(-step);
        return (after.x - before.x) / metal::max(after.y + before.y, 1.0F);
    };
    const float2 slope = metal::clamp(float2(rising(int2(1, 0)), rising(int2(0, 1))) * record.rise, -FLT_MAX, FLT_MAX);
    const float2 downhill = safe_normalize(slope);
    const float3 normal = safe_normalize(float3(-slope, 1.0F));
    const float2 lit = fold(Steps<shader_most_terrain_lights>(record.lights), float2(0.0F), [&](const uint index, const float2 sum) {
        const shader_terrain_light light = lights[index];
        const float3 toward(light.toward);
        const float2 heading = safe_normalize(toward.xy);
        const bool directed = metal::any(downhill != 0.0F) && metal::any(heading != 0.0F);
        const float weight = light.weight * (directed ? metal::mix(record.aspect, 1.0F, metal::abs(metal::dot(downhill, heading))) : 1.0F);
        return sum + weight * float2(metal::saturate(metal::dot(normal, toward)), 1.0F);
    });
    const float shade = 1.0F - record.strength * (1.0F - record.ambient) * (1.0F - safe_div(lit.x, lit.y));
    const float steepness = metal::precise::atan2(metal::length(slope), 1.0F) * (2.0F * M_1_PI_F);
    const float4 tone = ramp_sample(colors, 0U, record.colors, 0.0F, steepness);
    output.write(metal::isfinite(center) ? premultiply(float4(tone.rgb * shade, tone.a)) : float4(0.0F), gid);
}

// --- [LINE_CONVOLUTION]

[[kernel]] void convolution_noise(const metal::texture2d<float, metal::access::write> tile [[texture(0)]], constant uint& seed [[buffer(0)]], const uint2 gid [[thread_position_in_grid]]) {
    tile.write(float4(unit_draws(pcg(uint3(gid, seed))).x), gid);
}

[[kernel]] void convolution_field(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> vectors [[texture(1)]],
    constant shader_convolution_field& record [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 vector = vectors.read(gid).xy;
    const float length = metal::length(vector);
    const float2 unit = safe_normalize(vector);
    const float2 heading = record.axes != 0U ? float2(unit.x * unit.x - unit.y * unit.y, 2.0F * unit.x * unit.y) : unit;
    const float weight = metal::min(length / (metal::abs(record.lowest) + record.span), 1.0F);
    output.write(metal::isfinite(length) ? float4(weight * heading, metal::saturate((length - record.lowest) / record.span), 1.0F) : float4(0.0F), gid);
}

[[kernel]] void line_convolution(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> field [[texture(1)]],
    const metal::texture2d<float> noise [[texture(2)]],
    constant shader_line_convolution& record [[buffer(0)]],
    constant float4* const colors [[buffer(1)]],
    constant float2* const weights [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const float2 extent = float2(texture_extent(output));
    const float2 at = output_place(gid, extent);
    const bool axes = record.axes != 0U;
    const auto direction = [&](const float2 stored) {
        const auto halved = [&] {
            const float2 doubled = safe_normalize(stored);
            const float2 root = metal::sqrt(metal::max(0.5F + 0.5F * float2(doubled.x, -doubled.x), 0.0F));
            return metal::any(doubled != 0.0F) ? float2(root.x, metal::copysign(root.y, doubled.y)) : float2(0.0F);
        };
        return axes ? halved() : safe_normalize(stored);
    };
    const auto drawn = [&](const float2 place) { return noise.sample(tiled, place * record.grain + float2(record.drift, -record.drift)).r; };
    const float4 center = field.sample(smooth, at);
    const auto colored = [&] {
        const float2 stride = record.length / (extent * float(record.steps));
        const float2 own = direction(center.xy);
        const auto traced = [&](const uint side) {
            const float sense = side == 0U ? -1.0F : 1.0F;
            return fold(
                Steps<shader_most_convolution_steps>(record.steps),
                Streamline{at, sense * own, float2(0.0F)},
                [&](const uint index, const Streamline held) {
                    const float2 sampled = direction(field.sample(smooth, held.at + 0.5F * stride * held.heading).xy);
                    const float2 heading = sampled * (axes ? metal::copysign(1.0F, metal::dot(sampled, held.heading)) : sense);
                    const float2 next = held.at + stride * heading;
                    const float weight = weights[index][side];
                    const bool inside = metal::all(next > 0.0F && next < 1.0F) && metal::any(heading != 0.0F);
                    return inside ? Streamline{next, heading, held.sum + weight * float2(drawn(next), 1.0F)} : Streamline{held.at, float2(0.0F), held.sum};
                },
                [](const Streamline held) { return metal::any(held.heading != 0.0F); })
                .sum;
        };
        const float2 sum = float2(drawn(at), 1.0F) + (record.length > 0.0F ? traced(0U) + traced(1U) : float2(0.0F));
        const float streak = metal::saturate(0.5F + (sum.x / sum.y - 0.5F) * record.contrast * metal::sqrt(sum.y));
        const float4 color = ramp_sample(colors, 0U, record.colors, 0.0F, center.z / center.w);
        return premultiply(float4(color.rgb * metal::mix(1.0F - record.tint, 1.0F + record.tint, streak), color.a));
    };
    output.write(center.w > 0.0F ? colored() : float4(0.0F), gid);
}

// --- [SPECTROGRAM]

[[kernel]] void spectrogram_append(const metal::texture2d<float, metal::access::write> ring [[texture(0)]],
    const device float* const levels [[buffer(0)]],
    constant shader_spectrogram_column& record [[buffer(1)]],
    const uint bin [[thread_position_in_grid]]) {
    const float level = levels[bin];
    ring.write(float4(record.decibels != 0U ? level : level > 0.0F ? 20.0F * metal::log10(level) : -INFINITY), uint2(record.column, bin));
}

[[kernel]] void spectrogram_resolve(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> ring [[texture(1)]],
    constant shader_spectrogram& record [[buffer(0)]],
    constant float4* const colors [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const uint2 size = texture_extent(ring);
    const float2 back = 1.0F - output_place(gid, float2(texture_extent(output)));
    const uint age = metal::min(uint(back.x * float(size.x)), size.x - 1U);
    const float place = metal::mix(record.first_bin, record.last_bin, back.y);
    const float bin = metal::min(record.logarithmic != 0U ? metal::exp2(place) : place, float(size.y - 1U));
    const auto resolved = [&] {
        const auto [lower, upper] = clamped_pair<1, 2>(ring, int2(int((record.head + size.x - 1U - age) % size.x), int(bin)));
        const float2 levels(lower.r, upper.r);
        const float2 held = metal::select(float2(record.lowest), levels, metal::isfinite(levels));
        return premultiply(ramp_sample(colors, 0U, record.colors, 0.0F, (metal::mix(held.x, held.y, metal::fract(bin)) - record.lowest) / record.span));
    };
    output.write(age < record.populated ? resolved() : float4(0.0F), gid);
}
