#include <metal_stdlib>

#include "graphics/imaging/filters/local_tone.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler half_step(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto field_at(const metal::texture2d_array<float, metal::access::sample> fields, const float2 at, const float level, const Local_tone tone, const uint first) -> float2 {
    const uint last = local_tone::reference_count(tone) - 1U;
    const float place = metal::clamp((level - tone.first_reference) / tone.reference_spacing, 0.0F, float(last));
    const uint low = metal::min(uint(place), last - 1U);
    const float4 near = fields.sample(half_step, at, first + low / 2U);
    return low % 2U == 0U ? metal::mix(near.xy, near.zw, place - float(low)) : metal::mix(near.zw, fields.sample(half_step, at, first + low / 2U + 1U).xy, place - float(low));
}

auto local_change(const metal::texture2d_array<float, metal::access::sample> fields, const float2 at, const float level, const Local_tone tone) -> float2 {
    return field_at(fields, at, level, tone, 1U) / metal::max(fields.sample(half_step, at, 0U).y, FLT_MIN);
}

auto air_toward(const metal::texture2d<float, metal::access::sample> measured, const float2 uv, const Local_tone tone) -> float3 {
    return tone.measured_air != 0U ? cubic_bspline(measured, uv).rgb : float3(tone.haze.air);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void local_tone_fields(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::sample> air [[texture(2)]],
    constant Local_tone& parameters [[buffer(0)]]) {
    constexpr float4 across(0.125F, 0.375F, 0.375F, 0.125F);
    const uint2 position = grid_position();
    const Local_tone tone = parameters;
    const bool hazy = tone.haze.strength != 0.0F;
    const float3 light = hazy ? air_toward(air, 2.0F * shading::sample_position(position) / float2(texture_extent(picture)), tone) : float3(1.0F);
    const auto placed = [&](const float4 stored) {
        const float4 color = unpremultiply_translucent(stored);
        const float passed = hazy ? metal::powr(dehazing::least_transmission(color.rgb, light), tone.veil_power) : 0.0F;
        return float3(local_tone::light_level(color.rgb, tone), metal::saturate(color.a), passed);
    };
    const auto row = [&](const int y, const float weight) {
        const auto [a, b] = clamped_pair<2, 1>(picture, int2(2U * position), int2(-1, y));
        const auto [c, d] = clamped_pair<2, 1>(picture, int2(2U * position), int2(1, y));
        const metal::float3x4 taps = metal::transpose(metal::float4x3(placed(a), placed(b), placed(c), placed(d)));
        return metal::float3x4(taps[0], taps[1] * across * weight, taps[2]);
    };
    const metal::float3x4 window[] = {row(-1, across.x), row(0, across.y), row(1, across.z), row(2, across.w)};
    const auto summed = [&](const auto value) { return value(window[0]) + value(window[1]) + value(window[2]) + value(window[3]); };
    const float4 whole(1.0F);
    output.write(float4(summed([&](const metal::float3x4 taps) { return float2(metal::dot(taps[0], taps[1]), metal::dot(taps[1], whole)); }), 0.0F, 0.0F), position, 0U);
    const auto filtered = [&](const uint index) {
        const float reference = local_tone::reference_level(index, tone);
        return summed([&](const metal::float3x4 taps) {
            const auto field = local_tone::remapped(taps[0], reference, tone);
            const float4 near = taps[1] * field.nearness;
            return float4(metal::dot(field.tone, taps[1]), metal::dot(field.detail, taps[1]), metal::dot(taps[2], near), metal::dot(near, whole));
        });
    };
    const uint pairs = local_tone::reference_pairs(tone);
    each(Steps<local_tone_references / 2U>(pairs), [&](const uint pair) {
        const float4 low = filtered(2U * pair);
        const float4 high = filtered(2U * pair + 1U);
        output.write(float4(low.xy, high.xy), position, 1U + pair);
        return each(Steps<1U>(uint(hazy)), [&](const uint) { output.write(float4(low.zw, high.zw), position, 1U + pairs + pair); });
    });
}

[[kernel]] void local_tone_reduce(metal::texture2d_array<float, metal::access::write> output [[texture(0)]], metal::texture2d_array<float, metal::access::sample> finer [[texture(1)]]) {
    const uint3 position = grid_index();
    const float2 center = 2.0F * shading::sample_position(position.xy);
    const auto tap = [&](const float x, const float y) { return finer.sample(half_step, center + 0.75F * float2(x, y), position.z); };
    output.write(0.25F * (tap(-1.0F, -1.0F) + tap(1.0F, -1.0F) + tap(-1.0F, 1.0F) + tap(1.0F, 1.0F)), position.xy, position.z);
}

[[kernel]] void local_tone_collapse(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> fields [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> coarser [[texture(2)]],
    metal::texture2d<float, metal::access::sample> change [[texture(3)]],
    constant Local_tone& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Local_tone tone = parameters;
    const float2 at = shading::sample_position(position);
    const float2 mean = fields.read(position, 0U).xy;
    const auto changed = [&] {
        const float level = mean.x / mean.y;
        const float2 fine = local_change(fields, at, level, tone);
        const auto detailed = [&] {
            const float2 band = fine - local_change(coarser, 0.5F * at, level, tone);
            return change.sample(half_step, 0.5F * at).r + band.x + tone.gain * band.y;
        };
        return tone.coarsest != 0U ? fine.x : detailed();
    };
    output.write(float4(mean.y > 0.0F ? changed() : 0.0F), position);
}

[[kernel]] void local_tone(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> fields [[texture(2)]],
    metal::texture2d<float, metal::access::sample> change [[texture(3)]],
    metal::texture2d_array<float, metal::access::sample> veils [[texture(4)]],
    metal::texture2d<float, metal::access::sample> air [[texture(5)]],
    metal::texture2d<float, metal::access::read> veil [[texture(6)]],
    constant Local_tone& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Local_tone tone = parameters;
    const float4 color = picture.read(position);
    const auto adjusted = [&] {
        const float2 at = shading::sample_position(position);
        const float3 straight = unpremultiply_translucent(color).rgb;
        const float level = local_tone::light_level(straight, tone);
        const auto toned = [&] {
            const float2 surround = local_change(fields, 0.5F * at, level, tone);
            return change.sample(half_step, 0.5F * at).r + local_tone::tone_change(level, tone) - surround.x - tone.gain * surround.y;
        };
        const auto cleared = [&] {
            const float3 light = air_toward(air, at / float2(texture_extent(picture)), tone);
            const auto found = [&] {
                const float2 passed = field_at(veils, metal::exp2(-float(tone.veil_level)) * at, level, tone, 1U + local_tone::reference_pairs(tone));
                return passed.y > 0.0F ? metal::powr(metal::saturate(passed.x / passed.y), 1.0F / tone.veil_power) : 1.0F;
            };
            const auto given = [&] { return metal::max(1.0F - metal::saturate(veil.read(position).r), dehazing::least_transmission(straight, light)); };
            return dehazing::dehazed(color, metal::is_null_texture(veil) ? found() : given(), {packed_float3(light), tone.haze.strength, tone.haze.minimum_transmission, tone.haze.air_tolerance});
        };
        const float4 clear = tone.haze.strength != 0.0F ? cleared() : color;
        return float4(clear.rgb * (metal::is_null_texture(change) ? 1.0F : metal::exp2(toned())), clear.a);
    };
    output.write(color.a > 0.0F ? adjusted() : color, position);
}
