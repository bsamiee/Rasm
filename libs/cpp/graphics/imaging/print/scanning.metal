#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "paper.h"
#include "scanning.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto tap_level(const float radius, const uint taps) -> float { return metal::max(0.0F, 0.5F * metal::log2(M_PI_F * radius * radius / float(taps))); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void scanned_sheet(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> sheet [[texture(1)]], constant Scanned_sheet& scan [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear, metal::mip_filter::linear);
    const uint2 position = grid_position();
    const float texel = scan.texel_size;
    const float2 point = pixel_offset(position, float2(texture_extent(output))) * texel;
    const uint field = pcg(uint3(scan.seed, 0U, 0U)).x;

    const float from_spine = point.x - scan.spine;
    const float reach = metal::abs(from_spine) / scan.gutter_reach;
    const float height = scan.gutter * metal::exp(-reach * reach);
    const float rise = -2.0F * from_spine / (scan.gutter_reach * scan.gutter_reach) * height;
    const float hidden = 0.5F * scan.gutter * scan.gutter / scan.gutter_reach * metal::copysign(metal::saturate(reach), from_spine);

    const bool slips = scan.drag > 0.0F || scan.sway > 0.0F;
    const auto slipped = [&](const float row) {
        const auto drift = [&](const uint axis) { return gradient_noise(row / scan.drag_length, branch(field, 11U + axis)) / noise_deviation; };
        return slips ? float2(scan.sway, scan.drag) * float2(drift(0U), drift(1U)) : float2(0.0F);
    };
    const float2 page = float2(texture_extent(sheet)) * texel;
    const float blur = scan.focus * height;
    constexpr uint blur_taps = 24U;
    const float level = tap_level(blur / texel, blur_taps);
    const auto seen = [&](const float2 step, const float row) {
        const float2 at = rotation(-scan.skew) * (point + step + float2(hidden, 0.0F) + slipped(row));
        return sheet.sample(smooth, at / page + 0.5F, metal::level(level));
    };
    const auto exposed = [&](const float2 step) {
        const float4 center = seen(step, point.y);
        const auto parted = [&] { return float4(seen(step, point.y - scan.split).r, center.g, seen(step, point.y + scan.split).b, center.a); };
        return scan.split > 0.0F && slips ? parted() : center;
    };
    const auto defocused = [&] {
        const float4 sum = fold(Steps<blur_taps>(), float4(0.0F), [&](const uint tap, const float4 held) {
            return held + exposed(blur * metal::sqrt((float(tap) + 0.5F) / float(blur_taps)) * bearing(math_golden_angle * float(tap)));
        });
        return sum / float(blur_taps);
    };
    const float4 paper = blur > 0.5F * texel ? defocused() : exposed(float2(0.0F));

    const auto falloff = [&](const float above) { return 1.0F / (1.0F + metal::pow(above / scan.lamp, 2.0F)); };
    const float lit = falloff(height) * metal::rsqrt(1.0F + rise * rise) * (1.0F - 0.5F * metal::saturate(-rise));
    const float2 past = metal::abs(rotation(-scan.skew) * point) - 0.5F * float2(scan.size);
    const float beside = metal::max(metal::max(past.x, past.y), 0.0F);
    const float shadow = scan.lift > 0.0F ? 1.0F - scan.shadow * metal::exp(-beside / scan.lift) : 1.0F;
    const float3 surface = paper.rgb * lit + (1.0F - paper.a) * float3(scan.lid) * shadow;

    const auto line = [&](const float at, const float width, const uint stream) {
        const auto octave = [&](const uint index) {
            const float finer = metal::exp2(2.0F * float(index));
            return gradient_noise(at * finer / width, branch(field, stream + index)) * noise_visibility(texel * finer / width) / noise_deviation;
        };
        return (octave(0U) + octave(1U) + octave(2U)) / metal::sqrt(3.0F);
    };
    const float gain = metal::exp(scan.streaks * line(point.x, scan.streak_width, 1U) + scan.banding * line(point.y, scan.drag_length, 5U));
    const float drift = scan.debris.drift > 0.0F ? uniform_cdf(gradient_noise(point / scan.debris.drift, branch(field, 13U)) / noise_deviation, float2(1.0F, 2.0F)) : 1.0F;
    const Boolean_model grains{.size = scan.debris.size, .least = 0.25F, .falloff = 2.0F, .levels = 3U, .spacing = scan.debris.spacing};
    const Boolean_model threads{.size = scan.debris.hair_length, .least = 0.25F, .spacing = scan.debris.hair_spacing};
    const float dust = scan.debris.spacing > 0.0F ? drift * specks(grains, point, texel, branch(field, 9U)) : 0.0F;
    const float fiber = scan.debris.hair_spacing > 0.0F ? drift * hairs(threads, point, texel, branch(field, 10U), scan.debris.hair_width) : 0.0F;
    const auto smeared = [&] {
        const float2 arc = 0.25F * scan.wipes.length * swell(point, float2(scan.wipes.length), 0.0F, branch(field, 14U)).slope * scan.wipes.length;
        const float patch = metal::saturate(swell(point, float2(0.5F * scan.wipes.length), 0.0F, branch(field, 16U)).value);
        return scan.wipes.amount * patch * metal::max(0.0F, varied(scan.wipes, point + arc, texel, branch(field, 15U)));
    };
    const float smear = scan.wipes.amount > 0.0F ? smeared() : 0.0F;
    const float3 light = metal::mix(surface * gain + smear, float3(scan.debris.color), metal::max(dust, fiber));
    output.write(float4(metal::max((light - scan.black) / (scan.white - scan.black), 0.0F), 1.0F), position);
}

[[kernel]] void photocopied(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> original [[texture(1)]], constant Photocopier& copier [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear, metal::mip_filter::linear);
    const uint2 position = grid_position();
    const float texel = copier.texel_size;
    const float2 page = float2(texture_extent(output)) * texel;
    const float2 point = pixel_offset(position, float2(texture_extent(output))) * texel;
    const uint field = pcg(uint3(copier.seed, 0U, 0U)).x;
    const float2 source = rotation(-copier.skew) * (point - float2(copier.shift)) / copier.enlargement;
    const auto darkness = [&](const float2 step, const float level) {
        const float4 seen = original.sample(smooth, (source + step) / page + 0.5F, metal::level(level));
        const float light = metal::sqrt(metal::max(rec709_luma(seen.rgb), 0.0F));
        return metal::mix(copier.open_lid, 1.0F - metal::saturate(seen.a > 0.0F ? light / metal::sqrt(seen.a) : 1.0F), seen.a);
    };
    const auto spread = [&](const float sigma, const auto taps) {
        const auto gathered = [&] {
            return fold(taps, 0.0F, [&](const uint tap, const float held) {
                const float radius = sigma * metal::sqrt(-2.0F * metal::log(1.0F - (float(tap) + 0.5F) / float(taps.count)));
                return held + darkness(radius * bearing(math_golden_angle * float(tap)), tap_level(M_SQRT2_F * sigma / texel, taps.count));
            }) / float(taps.count);
        };
        return sigma > 0.5F * texel ? gathered() : darkness(float2(0.0F), 0.0F);
    };
    const float near = spread(copier.blur, Steps<12U>());
    const float charge = near - (copier.starvation > 0.0F ? copier.starvation * near * spread(copier.starvation_reach, Steps<48U>()) : 0.0F);
    const float clumps = gradient_noise(point / copier.grain_size, branch(field, 1U)) / noise_deviation * noise_visibility(texel / copier.grain_size);
    const float faded = copier.supply + copier.fading.amount * varied(copier.fading, point, texel, branch(field, 2U));
    const float toner = metal::saturate(0.5F + copier.contrast * (charge * faded - copier.exposure + copier.grain * clumps * metal::smoothstep(0.0F, copier.exposure, near)));
    const Boolean_model spilled{.size = 2.0F * copier.grain_size, .least = 0.25F, .spacing = copier.stray_spacing};
    const Boolean_model damage{.size = 2.0F * copier.scar_size, .least = 0.25F, .spacing = copier.scar_spacing};
    const float stray = copier.stray_spacing > 0.0F ? specks(spilled, point, texel, branch(field, 3U)) : 0.0F;
    const float2 drum(point.x, point.y - copier.drum_length * metal::floor(point.y / copier.drum_length));
    const float scars = copier.scar_spacing > 0.0F ? specks(damage, drum, texel, branch(1U, 4U)) : 0.0F;
    const float light = 1.0F - metal::max(toner, metal::max(stray, scars));
    output.write(float4(float3(light * light), 1.0F), position);
}
