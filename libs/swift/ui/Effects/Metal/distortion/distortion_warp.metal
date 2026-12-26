#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/warp.h"
#include "graphics/imaging/warping/coordinate_maps.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint warp_most_taps = 4U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Layer_picture {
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

// --- [WARPING]

[[gnu::always_inline]] inline auto place_at(const Layer_site at, const float2 point) -> Site { return {at.site.bounds, at.site.bounds.xy + point, at.site.pixel, at.site.encoding, at.site.image}; }

[[gnu::always_inline]] inline auto layer_frame(const Layer_site at) -> Warp_frame { return {at.site.extent(), at.site.extent(), at.site.pixel, nullptr}; }

struct Warp {
    shader_varying share;

    [[gnu::always_inline]] auto moved(const Layer_site at, const float amount) const -> half4 {
        const auto measured = [&](const float2 point) {
            const Site place = place_at(at, point);
            return amount * varied(share, place, [&] { return at.clamped(place.position); });
        };
        const float2 middle = at.site.position - at.site.bounds.xy;
        const float level = measured(middle);
        const float2 slope = share.least == 1.0F ? float2(0.0F) : central_difference(measured, middle, 0.5F * at.site.pixel) / at.site.pixel;
        const auto share_at = [&](const float2 point) { return level + metal::dot(slope, point - middle); };
        const device uchar* const maps = at.site.payload;
        const Layer_picture picture{at, at.site.extent()};
        return at.site.shown(
            resampled<Map_records<uint(warp_map_limit), Map_parameters, Planar_map_parameters, Reprojection_map_parameters, Displacement_map_parameters, Polar_map_parameters, Shaken_map_parameters>,
                2U * warp_most_taps * warp_most_taps,
                true>(maps + sizeof(metal_step_header), next_record(maps), at.site.position - at.site.bounds.xy, layer_frame(at), share_at, picture));
    }

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

struct Displacement {
    shader_displacement record;

    [[gnu::always_inline]] auto moved(const Layer_site at, const float share) const -> half4 {
        constexpr Map_parameters mirrored{coordinate_map_code_displacement, metal_sampling_code_linear, metal_wrap_mode_code_mirror, metal_wrap_mode_code_mirror, 3};
        const auto height = [&](const float2 tap) __attribute__((always_inline)) {
            const Site place = place_at(at, tap);
            const auto color = [&] { return at.clamped(place.position); };
            return record.photographic != 0U ? straight_luma(at.site.linear(color())) : covered(record.map, place, color);
        };
        const auto trace = [&](const float2 point) {
            return float3(point + share * metal::clamp(relief_slope(height, point, record.radius) / relief_slope_gain, -1.0F, 1.0F) * record.strength, 1.0F);
        };
        const Layer_picture picture{at, at.site.extent()};
        const float2 point = at.site.position - at.site.bounds.xy;
        return at.site.shown(footprint_light<warp_most_taps>(mirrored, trace(point), point, layer_frame(at), trace, [&](const float3 seen, const float2) { return picture(mirrored, seen.xy); }));
    }

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

// --- [SHADING]

struct Ripple {
    shader_ripple record;

    [[gnu::always_inline]] auto moved(const Layer_site at, const float share) const -> half4 {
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

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

template <typename Effect, typename = decltype(metal::declval<const Effect>().moved(metal::declval<Layer_site>(), 1.0F))>
[[gnu::always_inline]] inline auto drawn(const Effect effect, const Layer_site at, const Blending_parameters blending, const float share) -> half4 {
    return joined(at, effect.moved(at, share), blending, 1.0F);
}

struct Emboss {
    shader_emboss record;

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 {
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
