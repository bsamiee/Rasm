#include <metal_stdlib>

#include "graphics/effects/warp.h"
#include "graphics/imaging/warping/coordinate_maps.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "view.h"

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Layer>
struct Layer_sampler {
    Layer_site<Layer> at;
    float2 extent;

    auto operator()(const Map_parameters map, const float2 point) const -> float4 {
        const float2 inset = 0.5F * metal::min(float2(at.site.pixel), extent);
        const float3 position = bounded_point(float3(point, 1.0F), extent, map);
        const auto light = [&](const float2 local) { return at.site.linear(at.clamped(at.site.bounds.xy + metal::clamp(local, inset, extent - inset))); };
        const float beyond = position.x - extent.x * metal::rint(position.x / extent.x);
        const auto joined = [&] { return metal::mix(light(float2(extent.x - inset.x, position.y)), light(float2(inset.x, position.y)), 0.5F + 0.5F * beyond / inset.x); };
        const bool seam = map.across == metal_wrap_mode_code_periodic && metal::abs(beyond) < inset.x;
        return present(point) ? position.z * (seam ? joined() : light(position.xy)) : float4(0.0F);
    }
};

template <typename Layer>
Layer_sampler(Layer_site<Layer>, float2) -> Layer_sampler<Layer>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SAMPLING]

template <typename Layer>
[[gnu::always_inline]] static inline auto layer_sample_site(const Layer_site<Layer> at, const float2 point) -> Site {
    return {at.site.bounds, at.site.bounds.xy + point, at.site.pixel, at.site.encoding, at.site.image};
}

template <typename Layer>
[[gnu::always_inline]] static inline auto layer_frame(const Layer_site<Layer> at, const thread float4* poses = nullptr) -> Warp_domain {
    return {at.site.extent(), at.site.extent(), at.site.pixel, nullptr, {}, poses};
}

// --- [DISPLACEMENT]

[[gnu::always_inline]] static inline auto layer_pose(const Pose_shake_parameters shake, const float time) -> float4 {
    const uint field = seeded(shake.seed);
    const uint lane = metal::simd_prefix_exclusive_sum(1U) % 4U;
    const auto band = [&](const uint first, const float rate) {
        const uint key = branch(field, first + lane);
        return fbm(time * rate + unit_draws(int4(0), key).x, shake.octaves, key);
    };
    const float sway = shake.tremor < 1.0F || shake.coupling != 0.0F ? band(0U, shake.sway) : 0.0F;
    const float movement = shake.tremor > 0.0F ? metal::mix(sway, band(4U, shake.rate), shake.tremor) : sway;
    const float2 translation(metal::quad_broadcast(movement, 0U), metal::quad_broadcast(movement, 1U));
    const float angle = shake.rotation * metal::mix(metal::quad_broadcast(movement, 2U), metal::quad_broadcast(sway, 0U), shake.coupling);
    const float zoom = shake.zoom > 0.0F && shake.zoom != 1.0F ? metal::fast::powr(shake.zoom, metal::quad_broadcast(movement, 3U)) : 1.0F;
    return float4(float2(shake.amplitude) * translation, bearing(angle) / zoom);
}

struct Warp {
    shader_varying share;

    template <typename Layer,
        typename Read,
        typename Maps =
            Coordinate_map_visitor<uint(warp_map_limit), Map_parameters, Planar_map_parameters, Reprojection_map_parameters, Displacement_map_parameters, Polar_map_parameters, Shaken_map_parameters>>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at, const Effect_mask<Read> mask) const -> float4 {
        const float2 middle = at.site.position - at.site.bounds.xy;
        const auto measured = [&](const float2 point) {
            const Site place = layer_sample_site(at, point);
            const float amount = metal::all(point == middle) ? mask.amount : mask(place.position);
            return amount == 0.0F || share.value == 0.0F ? 0.0F : amount * (share.least == 1.0F ? share.value : varied(share, place, [&] { return at.clamped(place.position); }));
        };
        const bool varying = share.value != 0.0F && (mask.varies || (share.least != 1.0F && mask.amount != 0.0F && share.coverage.kind != shader_coverage_kind_constant));
        const device uchar* const maps = at.site.payload;
        const device uchar* const first = maps + sizeof(metal_step_header);
        const device uchar* const end = next_record(maps);

        struct Prepared {
            Mapped_coordinate center;
            const device uchar* next;
        };

        float4 poses[Maps::most];
        const Warp_domain frame = layer_frame(at, poses);
        const auto advance = [&](const uint index, const Prepared held) {
            const auto record = held.next;
            const auto next = next_record(record);
            const Map_parameters map = parameters_of<Map_parameters>(record);
            const bool field = map.kind == coordinate_map_code_displacement && parameters_of<Displacement_map_parameters>(record).field == displacement_code_turbulence;
            const bool prefix = held.center.next == record && !field;
            const float3 from = held.center.point;
            const auto trace = [&](const auto parameters) __attribute__((always_inline)) {
                const Warp_domain within = with<&Warp_domain::payload, &Warp_domain::poses>(frame, payload_after<decltype(parameters)>(record), poses + index);
                return prefix && from.z > 0.0F ? float3(1.0F, 1.0F, from.z) * map_point(parameters, from.xy, within) : from;
            };
            const auto shaken = [&]() __attribute__((always_inline)) {
                const auto motion = parameters_of<Shaken_map_parameters>(record);
                poses[index] = layer_pose(motion.shake, motion.time);
                return trace(motion);
            };
            const float3 reached = map.kind == coordinate_map_code_shaken ? shaken() : Maps::with(record, trace);
            const float3 valid = present(reached) ? reached : float3(middle, 0.0F);
            const float3 point = next < end ? bounded_point(valid, frame.output, map) : valid;
            return Prepared{prefix ? Mapped_coordinate{point, record, next, index + 1U} : held.center, next};
        };
        const Prepared start{{float3(middle, 1.0F), nullptr, first, 0U}, first};
        const Mapped_coordinate base = fold(Steps<Maps::most>(), start, advance, [&](const Prepared held) { return held.next < end; }).center;
        const bool turbulent = base.next < end;
        const float2 shift = turbulent ? turbulent_shift(base, end, frame) : float2(0.0F);
        const metal::float2x2 slopes(metal::dfdx(shift), metal::dfdy(shift));
        const float2 dx = metal::dfdx(middle);
        const float2 dy = metal::dfdy(middle);
        const float determinant = wedge(dx, dy);
        const metal::float2x2 inverse(float2(dy.y, -dx.y), float2(-dy.x, dx.x));
        const auto trace = [&](const float2 point) {
            const float2 distance = safe_div(inverse * (point - middle), float2(determinant));
            return map_coordinate<Maps, true>(first, end, float3(point, 1.0F), frame, true, 0U, shift + slopes * distance).point;
        };
        const Mapped_coordinate center = turbulent ? after_turbulence<Maps>(base, end, frame, shift) : base;
        const Layer_sampler picture{at, at.site.extent()};
        return at.site.shown(resample_warp<Maps, uint(warp_axis_limit) * uint(warp_axis_limit)>(first, middle, frame, center, trace, measured, picture, measured(middle), varying));
    }
};

struct Displacement {
    shader_displacement record;

    template <typename Layer, typename Read>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at, const Effect_mask<Read> mask) const -> float4 {
        constexpr Map_parameters mirrored{coordinate_map_code_displacement, metal_sampling_code_linear, metal_wrap_mode_code_mirror, metal_wrap_mode_code_mirror, 3};
        const auto height = [&](const float2 tap) __attribute__((always_inline)) {
            const Site place = layer_sample_site(at, tap);
            const auto color = [&] { return at.clamped(place.position); };
            return record.photographic != 0U ? straight_luma(at.site.linear(color())) : covered(record.map, place, color);
        };
        const auto trace = [&](const float2 point) { return float3(point + metal::clamp(relief_slope(height, point, record.radius) / relief_slope_gain, -1.0F, 1.0F) * record.strength, 1.0F); };
        const auto measured = [&](const float2 tap) { return mask(at.site.bounds.xy + tap); };
        const Layer_sampler picture{at, at.site.extent()};
        const float2 point = at.site.position - at.site.bounds.xy;
        const Warp_footprint footprint{mirrored, layer_frame(at), point, trace(point), mask.amount, mask.varies};
        const auto refine = [&](const float3 estimate, const float2 tap) { return mask.varies ? trace(tap) : estimate; };
        const auto shade = [&](const float3 seen, const float2, const float) { return picture(mirrored, seen.xy); };
        return at.site.shown(footprint.filtered<2U * uint(mirrored.reach) + 1U>(trace, measured, refine, shade));
    }
};

// --- [RELIEF]

struct Ripple {
    shader_ripple record;

    template <typename Layer, typename Read>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at, const Effect_mask<Read> mask) const -> float4 {
        const float share = mask.amount;
        const float2 position = at.site.position - at.site.bounds.xy;
        const auto waves = at.site.items<shader_ripple_wave>();
        const auto waved = [&](const shader_ripple_wave wave) {
            const float2 delta = position - wave.origin;
            const float behind = metal::max(wave.speed * wave.elapsed - metal::length(delta), 0.0F);
            const float height = metal::exp(-behind * wave.decay) * metal::sin(behind * wave.frequency);
            return height * float3(safe_normalize(delta) * -wave.amplitude, height > 0.0F ? wave.crest : 0.0F);
        };
        const float3 ripple = fold(Steps<shader_ripple_most_waves>(record.count), float3(0.0F), [&](const uint index, const float3 sum) { return sum + waved(waves[index]); });
        const float2 seen = at.site.position - share * ripple.xy;
        const float4 color = record.pinned != 0U ? at.clamped(seen) : at.sample(seen);
        return lit_surface(at.site.encoding, color, float3(share * ripple.z));
    }
};

struct Emboss {
    shader_emboss record;

    template <typename Layer>
    auto operator()(const thread Layer_site<Layer>& at) const -> float4 {
        const auto relief = [&] {
            const float2 shift = record.facing * record.radius;
            const auto height = [&](const float2 point) { return at.site.linear(at.clamped(point)); };
            const float4 high = height(at.site.position + shift);
            const float4 low = height(at.site.position - shift);
            return record.strength * (straight_luma(high) - straight_luma(low)) * metal::min(high.a, low.a);
        };
        const float shading = record.radius > 0.0F && record.strength != 0.0F ? relief() : 0.0F;
        const float4 source = at.center();
        const auto shaded = [&] { return at.site.shown(map_unpremultiplied(at.site.linear(source), [&](const float3 rgb) { return metal::mix(rgb, record.midpoint, record.gray) + shading; })); };
        return source.a > 0.0F && (shading != 0.0F || record.gray > 0.0F) ? shaded() : source;
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("warp", Warp);
INSTANTIATE_NAMED_VIEW("displacement", Displacement);
INSTANTIATE_NAMED_EFFECT("image_displacement", Displacement);
INSTANTIATE_NAMED_VIEW("ripple", Ripple);
INSTANTIATE_NAMED_EFFECT("image_ripple", Ripple);
INSTANTIATE_NAMED_VIEW("emboss", Emboss);
INSTANTIATE_NAMED_EFFECT("image_emboss", Emboss);

[[kernel]] void warp_strength(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const metal::texture2d<half> mask [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_varying& strength [[buffer(1)]],
    constant shader_limit& limit [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const auto color = [&] { return source.read(pixel); };
    const Site site = texture_site(pixel, texture_extent(output), frame, image);
    const float amount = limit_amount(limit, with<&Site::image>(site, mask), color);
    const float level = amount <= 0.0F ? 0.0F : amount * (strength.least == 1.0F ? strength.value : varied(strength, site, color));
    output.write(float4(metal::fma(0.5F, level, 0.5F), amount, 0.0F, 0.0F), pixel);
}

[[kernel]] void moved_image(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    const metal::texture2d<float, metal::access::read> strength [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant metal_display_encoding& picture_encoding [[buffer(1)]],
    constant metal_display_encoding& destination [[buffer(2)]],
    constant Blending_parameters& blending [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const auto moved = [&] {
        const float4 color = picture.read(pixel);
        const auto joined = [&] { return effect_mixed(frame.encoding, blending, source.read(pixel), convert_display_encoding(color, picture_encoding, frame.encoding), 1.0F); };
        return replaces(blending.mode) ? convert_display_encoding(color, picture_encoding, destination) : convert_display_encoding(joined(), frame.encoding, destination);
    };
    output.write(strength.read(pixel).g > 0.0F ? moved() : convert_display_encoding(source.read(pixel), frame.encoding, destination), pixel);
}
