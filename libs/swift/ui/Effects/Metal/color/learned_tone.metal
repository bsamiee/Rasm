#include <metal_stdlib>

#include "graphics/effects/color.h"
#include "graphics/shading/color.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void learned_tone_predict(metal::texture3d<float, metal::access::write> gain [[texture(0)]],
    metal::texture3d<float, metal::access::write> offset [[texture(1)]],
    metal::texture2d<float, metal::access::sample> thumbnail [[texture(2)]],
    const device shader_learned_tone_model& model [[buffer(0)]],
    constant float& thumbnail_radius [[buffer(1)]],
    threadgroup float4* const guide [[threadgroup(0)]],
    const uint3 cell [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]],
    const uint3 size [[threads_per_threadgroup]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float3 extent(gain.get_width(), gain.get_height(), gain.get_depth());
    const float2 at = (float2(cell.xy) + 0.5F) / extent.xy;
    const float3 position(float(cell.z) / (extent.z - 1.0F), at);
    const uint site = local.y * size.x + local.x;
    const auto sampled = [&] {
        const auto taps = [&](const auto... i) { return (... + thumbnail.sample(linear, at + float2(i % 3 - 1, i / 3 - 1) * (thumbnail_radius / extent.xy))); };
        return unpremultiply(thumbnail_radius > 0.0F ? taps(0, 1, 2, 3, 4, 5, 6, 7, 8) : thumbnail.sample(linear, at));
    };
    const auto shared = [&] {
        static_cast<void>(local.z == 0U ? guide[site] = sampled() : float4(0.0F));
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return guide[site];
    };
    const float3 image = (size.z > 1U ? shared() : sampled()).rgb;
    const auto activation = [&](const uint unit) {
        const auto row = model.hidden[unit];
        return metal::max(0.0F, metal::dot(image, float3(row.color)) + metal::dot(position, float3(row.position)) + row.bias);
    };
    const float4 first(activation(0U), activation(1U), activation(2U), activation(3U));
    const float4 second(activation(4U), activation(5U), activation(6U), activation(7U));
    const auto output_row = [&](const device shader_tone_output_row* const rows) __attribute__((always_inline)) {
        const auto coefficient = [&](const uint channel) {
#pragma METAL fp math_mode(safe)
            const auto row = rows[channel];
            const float value = metal::dot(first, float4(row.first)) + metal::dot(second, float4(row.second)) + row.bias;
            constexpr float limit = float(metal::numeric_limits<half>::max());
            return metal::isnan(value) ? 0.0F : metal::clamp(value, -limit, limit);
        };
        return float4(coefficient(0U), coefficient(1U), coefficient(2U), 0.0F);
    };
    gain.write(output_row(model.gain), cell);
    offset.write(output_row(model.offset), cell);
}

[[kernel]] void learned_tone(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture3d<float, metal::access::sample> gain [[texture(2)]],
    metal::texture3d<float, metal::access::sample> offset [[texture(3)]],
    constant shader_learned_tone_grade& grade [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float4 color = source.read(id);
    const auto adjusted = [&]() __attribute__((always_inline)) {
        const float light = metal::saturate((rec709_luma(color.rgb / color.a) - grade.luminance.x) / (grade.luminance.y - grade.luminance.x));
        const float depth = float(gain.get_depth());
        const float3 at((float2(id) + 0.5F) / float2(output.get_width(), output.get_height()), (light * (depth - 1.0F) + 0.5F) / depth);
        const float3 stops = metal::clamp(gain.sample(linear, at).rgb, grade.gain_stops.x, grade.gain_stops.y);
        const float3 graded = metal::fma(color.rgb, metal::fast::exp2(stops), offset.sample(linear, at).rgb * color.a);
        return float4(metal::mix(color.rgb, graded, grade.strength), color.a);
    };
    output.write(grade.strength > 0.0F && color.a > 0.0F ? adjusted() : color, id);
}
