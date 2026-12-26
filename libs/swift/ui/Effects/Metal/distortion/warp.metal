#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/warp.h"
#include "graphics/imaging/warping/coordinate_maps.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Layer_sampler {
    Layer_site at;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SAMPLING]

[[gnu::always_inline]] static inline auto layer_sample_site(const Layer_site at, const float2 point) -> Site {
    return {at.site.bounds, at.site.bounds.xy + point, at.site.pixel, at.site.encoding, at.site.image};
}

[[gnu::always_inline]] static inline auto layer_frame(const Layer_site at) -> Warp_domain { return {at.site.extent(), at.site.extent(), at.site.pixel, nullptr}; }

[[gnu::always_inline]] static inline auto strength_at(const Applied_coverage limit, const Layer_site at, const Site place) -> float {
    return limit.varies() ? limit_amount(limit.record, with<&Site::image>(place, limit.mask), [&] { return at.clamped(place.position); }) : limit.amount;
}

// --- [DISPLACEMENT]

struct Warp {
    shader_varying share;

    template <
        typename Maps =
            Coordinate_map_visitor<uint(warp_map_limit), Map_parameters, Planar_map_parameters, Reprojection_map_parameters, Displacement_map_parameters, Polar_map_parameters, Shaken_map_parameters>>
    [[gnu::always_inline]] auto sample_displaced(const Layer_site at, const Applied_coverage limit) const -> half4 {
        const float2 middle = at.site.position - at.site.bounds.xy;
        const auto measured = [&](const float2 point) {
            const Site place = layer_sample_site(at, point);
            const float amount = metal::all(point == middle) ? limit.amount : strength_at(limit, at, place);
            return amount == 0.0F || share.value == 0.0F ? 0.0F : amount * (share.least == 1.0F ? share.value : varied(share, place, [&] { return at.clamped(place.position); }));
        };
        const bool varying = share.value != 0.0F && (limit.varies() || (share.least != 1.0F && limit.amount != 0.0F && share.coverage.kind != shader_coverage_kind_constant));
        const device uchar* const maps = at.site.payload;
        const device uchar* const first = maps + sizeof(metal_step_header);
        const device uchar* const end = next_record(maps);
        float4 poses[warp_map_limit];
        const auto posed = [&](const uint index, const device uchar* record) {
            const auto shaken = [&] {
                const auto motion = parameters_of<Shaken_map_parameters>(record);
                return metal::simd_broadcast_first(metal::simd_is_first() ? shake_pose(motion.shake, motion.time) : float4(0.0F));
            };
            poses[index] = parameters_of<Map_parameters>(record).kind == coordinate_map_code_shaken ? shaken() : float4(0.0F);
            return next_record(record);
        };
        fold(Steps<Maps::most>(), first, posed, [&](const device uchar* record) { return record < end; });
        const Warp_domain frame{at.site.extent(), at.site.extent(), at.site.pixel, nullptr, {}, poses};
        const Mapped_coordinate base = map_coordinate<Maps>(first, end, float3(middle, 1.0F), frame);
        const bool turbulent = base.next < end;
        const float2 shift = turbulent ? turbulent_shift(base, end, frame) : float2(0.0F);
        const metal::float2x2 slopes(metal::dfdx(shift), metal::dfdy(shift));
        const float2 dx = metal::dfdx(middle);
        const float2 dy = metal::dfdy(middle);
        const float determinant = dx.x * dy.y - dx.y * dy.x;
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

    [[gnu::always_inline]] auto sample_displaced(const Layer_site at, const Applied_coverage limit) const -> half4 {
        constexpr Map_parameters mirrored{coordinate_map_code_displacement, metal_sampling_code_linear, metal_wrap_mode_code_mirror, metal_wrap_mode_code_mirror, 3};
        const auto height = [&](const float2 tap) __attribute__((always_inline)) {
            const Site place = layer_sample_site(at, tap);
            const auto color = [&] { return at.clamped(place.position); };
            return record.photographic != 0U ? straight_luma(at.site.linear(color())) : covered(record.map, place, color);
        };
        const auto trace = [&](const float2 point) { return float3(point + metal::clamp(relief_slope(height, point, record.radius) / relief_slope_gain, -1.0F, 1.0F) * record.strength, 1.0F); };
        const auto measured = [&](const float2 tap) { return strength_at(limit, at, layer_sample_site(at, tap)); };
        const Layer_sampler picture{at, at.site.extent()};
        const float2 point = at.site.position - at.site.bounds.xy;
        const Warp_footprint footprint{mirrored, layer_frame(at), point, trace(point), limit.amount, limit.varies()};
        const auto refine = [&](const float3 estimate, const float2 tap) { return limit.varies() ? trace(tap) : estimate; };
        const auto shade = [&](const float3 seen, const float2, const float) { return picture(mirrored, seen.xy); };
        return at.site.shown(footprint.filtered<2U * uint(mirrored.reach) + 1U>(trace, measured, refine, shade));
    }
};

// --- [RELIEF]

struct Ripple {
    shader_ripple record;

    [[gnu::always_inline]] auto sample_displaced(const Layer_site at, const Applied_coverage limit) const -> half4 {
        const float share = limit.amount;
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
        const half4 color = record.pinned != 0U ? at.clamped(seen) : at.sample(seen);
        return lit_surface(at.site.encoding, color, float3(share * ripple.z));
    }
};

struct Emboss {
    shader_emboss record;

    auto operator()(const Layer_site at) const -> half4 {
        const auto relief = [&] {
            const float2 shift = record.facing * record.radius;
            const auto height = [&](const float2 point) { return at.site.linear(at.clamped(point)); };
            const float4 high = height(at.site.position + shift);
            const float4 low = height(at.site.position - shift);
            return record.strength * (straight_luma(high) - straight_luma(low)) * metal::min(high.a, low.a);
        };
        const float shading = record.radius > 0.0F && record.strength != 0.0F ? relief() : 0.0F;
        const half4 source = at.center();
        const auto shaded = [&] { return at.site.shown(map_unpremultiplied(at.site.linear(source), [&](const float3 rgb) { return metal::mix(rgb, record.midpoint, record.gray) + shading; })); };
        return source.a > 0.0H && (shading != 0.0F || record.gray > 0.0F) ? shaded() : source;
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_EFFECT("warp", SwiftUI::Layer, Warp);
INSTANTIATE_IMAGE_EFFECT("displacement", SwiftUI::Layer, Displacement);
INSTANTIATE_IMAGE_EFFECT("ripple", SwiftUI::Layer, Ripple);
INSTANTIATE_IMAGE_EFFECT("emboss", SwiftUI::Layer, Emboss);

[[kernel]] void warp_strength(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const metal::texture2d<half> mask [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_varying& strength [[buffer(1)]],
    constant shader_limit& limit [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const auto color = [&] { return source.read(pixel); };
    const Site site = texture_sample_site(pixel, texture_extent(output), frame, image);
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
        const auto joined = [&] { return blended(frame.encoding, source.read(pixel), convert_display_encoding(color, picture_encoding, frame.encoding), blending); };
        return replaces(blending.mode) ? convert_display_encoding(color, picture_encoding, destination) : convert_display_encoding(joined(), frame.encoding, destination);
    };
    output.write(strength.read(pixel).g > 0.0F ? moved() : convert_display_encoding(source.read(pixel), frame.encoding, destination), pixel);
}
