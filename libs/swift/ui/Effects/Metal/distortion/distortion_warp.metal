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

template <bool Inverse>
struct Polar {
    float3 record;

    auto operator()(const Layer_site at, const float2 point) const -> float2 { return polar_point(point, at.site.extent(), record.xy, Inverse); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RESAMPLING]

template <typename Field>
inline auto seam_feather(const Field) -> float {
    return 0.0F;
}

template <bool Inverse>
inline auto seam_feather(const Polar<Inverse> field) -> float {
    return field.record.z;
}

template <metal_wrap_mode_code Across, metal_wrap_mode_code Down>
[[gnu::always_inline]] inline auto reframed(const Layer_site at, const float2 from, const float2 target, const float share, const float feather = 0.0F) -> half4 {
    const float2 extent = at.site.extent();
    const float2 inset = 0.5F * metal::min(float2(at.site.pixel), extent);
    const bool2 periodic(Across == metal_wrap_mode_code_periodic, Down == metal_wrap_mode_code_periodic);
    const float2 to = from + share * (present(target) ? shortest_way(target - from, extent, periodic) : float2(0.0F));
    const auto wrapped = [](const metal_wrap_mode_code mode, const float point, const float length) { return mode == metal_wrap_mode_code_clamp ? point : folded(mode, point, length, 0.0F).x; };
    const float2 position(wrapped(Across, to.x, extent.x), wrapped(Down, to.y, extent.y));
    const auto sample = [&](const float2 local) { return at.clamped(at.site.bounds.xy + metal::clamp(local, inset, extent - inset)); };
    const auto light = [&](const float2 local) { return at.site.linear(sample(local)); };
    const auto closed = [&] {
        const float beyond = position.x - extent.x * metal::rint(position.x / extent.x);
        const auto joined = [&] { return metal::mix(light(float2(extent.x - inset.x, position.y)), light(float2(inset.x, position.y)), 0.5F + 0.5F * beyond / inset.x); };
        return metal::abs(beyond) < inset.x ? at.site.shown(joined()) : sample(position);
    };
    return !periodic.x ? sample(position) : feather > 0.0F ? at.site.shown(polar_sample(position, extent.x, feather * share, light)) : closed();
}

template <typename Field, metal_wrap_mode_code Across = metal_wrap_mode_code_mirror, metal_wrap_mode_code Down = metal_wrap_mode_code_mirror>
struct Mapped {
    Field field;

    auto moved(const Layer_site at, const float share) const -> half4 {
        const float pixel = at.site.pixel;
        const float2 from = at.site.position - at.site.bounds.xy;
        const float2 target = field(at, from);
        const auto seen = [&](const float2 point, const float2 shown) { return reframed<Across, Down>(at, point, shown, share, seam_feather(field)); };
        const auto spanned = [&](const float2 step) { return share * metal::length(field(at, from + step) - target) / pixel; };
        const float2 reach(spanned(float2(pixel, 0.0F)), spanned(float2(0.0F, pixel)));
        const uint2 taps = present(reach) ? uint2(metal::clamp(metal::ceil(reach - 0.5F), 1.0F, float(warp_most_taps))) : uint2(1U);
        const auto light = [&](const float2 offset) {
            const float2 point = from + pixel * offset;
            return at.site.linear(seen(point, field(at, point)));
        };
        return metal::any(taps > 1U) ? at.site.shown(footprint_average<warp_most_taps>(taps, light)) : seen(from, target);
    }

    auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

template <typename Field, metal_wrap_mode_code Across, metal_wrap_mode_code Down>
[[gnu::always_inline]] inline auto drawn(const Mapped<Field, Across, Down> warp, const Layer_site at, const Blending_parameters blending, const float share) -> half4 {
    return joined(at, warp.moved(at, share), blending, 1.0F);
}

// --- [FIELDS]

inline auto short_side(const Layer_site at) -> float { return metal::min(at.site.extent().x, at.site.extent().y); }

inline auto place_at(const Layer_site at, const float2 point) -> Coverage_place { return {at.site.bounds, at.site.bounds.xy + point, at.site.pixel, at.site.encoding, at.site.image}; }

struct Heat_haze {
    shader_heat_haze record;

    auto operator()(const Layer_site at, const float2 point) const -> float2 {
        const Coverage_place place = place_at(at, point);
        const float2 amount = varied(record.amplitude, place, [&] { return at.clamped(place.position); }) * float2(1.0F, record.vertical);
        const float2 offset = (point - 0.5F * at.site.extent()) / short_side(at);
        const float2 most = metal::abs(amount);
        return point + short_side(at) * metal::clamp(turbulent(offset, record.source, record.seed, amount) - offset, -most, most);
    }
};

struct Lens_warp {
    shader_lens_warp record;

    auto operator()(const Layer_site at, const float2 point) const -> float2 {
        const float2 middle = at.site.half_size();
        const float radius = metal::length(middle);
        const float2 seen = float2(record.center) + (point - middle) / radius * float2(record.scale);
        return middle + radius * (record.inverse != 0U ? undistorted(record.lens, seen) : distorted(record.lens, seen));
    }
};

struct Planar {
    metal_packed_float4x4 homography;

    auto operator()(const Layer_site at, const float2 point) const -> float2 { return planar_point(transform(homography), point / at.site.extent()).xy * at.site.extent(); }
};

struct Panorama {
    shader_panorama record;

    auto operator()(const Layer_site at, const float2 point) const -> float2 {
        const auto [output, input, turn] = record;
        return reprojected(output, window_of(output), input, window_of(input), turn, point / at.site.extent() * extent_of(output)) / extent_of(input) * at.site.extent();
    }
};

struct Edge_curl {
    shader_edge_curl record;

    auto operator()(const Layer_site at, const float2 point) const -> float2 {
        const float2 extent = at.site.extent();
        const float down = point.y / extent.y;
        const auto [top, bottom] = 1.0F - metal::smoothstep(0.0F, record.band, float2(down, 1.0F - down));
        return point + float2((point.x - 0.5F * extent.x) * record.pinch * (top + bottom), record.curl * (top - bottom));
    }
};

struct Liquify {
    shader_liquify record;

    auto operator()(const Layer_site at, const float2 point) const -> float2 {
        return brushed(point, at.site.extent() * record.center, record.travel, record.radius, record.pressure, record.turn, record.falloff);
    }
};

struct Mesh_warp {
    shader_mesh_warp record;

    auto operator()(const Layer_site at, const float2 point) const -> float2 {
        const float2 middle = 0.5F * at.site.extent();
        const float2 radial = point - middle;
        const float weight = metal::saturate(1.0F - metal::length_squared(2.0F * radial / short_side(at)));
        return middle + rotation(weight * record.twist) * radial * (1.0F + weight * record.bulge) + at.site.extent() * record.offset;
    }
};

template <typename Field>
struct Centered {
    float2 origin;

    auto operator()(const Layer_site at, const float2 point) const -> float2 { return displaced(point, origin * at.site.extent(), short_side(at), *at.site.items<Field>()); }
};

struct Shake {
    float time;

    auto operator()(const Layer_site at, const float2 point) const -> float2 { return shaken_point(point, at.site.extent(), *at.site.items<Pose_shake_parameters>(), time); }
};

struct Displacement {
    shader_displacement record;

    auto operator()(const Layer_site at, const float2 point) const -> float2 {
        const auto height = [&](const float2 tap) __attribute__((always_inline)) {
            const Coverage_place place = place_at(at, tap);
            const auto color = [&] { return at.clamped(place.position); };
            return record.photographic != 0U ? straight_luma(at.site.linear(color())) : covered(record.map, place, color);
        };
        return point + metal::clamp(relief_slope(height, point, record.radius) / relief_slope_gain, -1.0F, 1.0F) * record.strength;
    }
};

// --- [SHADING]

struct Ripple {
    uint count;

    auto moved(const Layer_site at, const float share) const -> half4 {
        const float2 position = at.site.position - at.site.bounds.xy;
        const auto waves = at.site.items<shader_ripple_wave>();
        const auto waved = [&](const shader_ripple_wave wave) {
            const float2 delta = position - wave.origin;
            const float lag = metal::fast::length(delta) - wave.speed * wave.elapsed;
            const float ring = metal::fast::exp(-metal::abs(lag) * wave.decay);
            const auto [crest, slope] = bearing(lag * wave.frequency);
            return ring * float3(safe_normalize(delta) * (wave.amplitude * slope), wave.crest * metal::max(crest, 0.0F));
        };
        const float3 ripple = fold(Steps<shader_ripple_most_waves>(count), float3(0.0F), [&](const uint index, const float3 sum) { return sum + waved(waves[index]); });
        const half4 color = reframed<metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp>(at, position, position - ripple.xy, share);
        return lit_surface(at.site.encoding, color, float3(share * ripple.z));
    }

    auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

[[gnu::always_inline]] inline auto drawn(const Ripple ripple, const Layer_site at, const Blending_parameters blending, const float share) -> half4 {
    return joined(at, ripple.moved(at, share), blending, 1.0F);
}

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

INSTANTIATE_IMAGE_EFFECT("heat_haze", SwiftUI::Layer, Mapped<Heat_haze, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp>);
INSTANTIATE_IMAGE_EFFECT("lens_warp", SwiftUI::Layer, Mapped<Lens_warp>);
INSTANTIATE_IMAGE_EFFECT("planar_warp", SwiftUI::Layer, Mapped<Planar>);
INSTANTIATE_IMAGE_EFFECT("panorama_warp", SwiftUI::Layer, Mapped<Panorama>);
INSTANTIATE_IMAGE_EFFECT("panorama_periodic", SwiftUI::Layer, Mapped<Panorama, metal_wrap_mode_code_periodic, metal_wrap_mode_code_clamp>);
INSTANTIATE_IMAGE_EFFECT("edge_curl", SwiftUI::Layer, Mapped<Edge_curl>);
INSTANTIATE_IMAGE_EFFECT("liquify", SwiftUI::Layer, Mapped<Liquify>);
INSTANTIATE_IMAGE_EFFECT("mesh_warp", SwiftUI::Layer, Mapped<Mesh_warp>);
INSTANTIATE_IMAGE_EFFECT("twirl_warp", SwiftUI::Layer, Mapped<Centered<Twirl_parameters>>);
INSTANTIATE_IMAGE_EFFECT("bulge_warp", SwiftUI::Layer, Mapped<Centered<Bulge_parameters>>);
INSTANTIATE_IMAGE_EFFECT("wave_warp", SwiftUI::Layer, Mapped<Centered<Wave_parameters>>);
INSTANTIATE_IMAGE_EFFECT("kaleidoscope_warp", SwiftUI::Layer, Mapped<Centered<Kaleidoscope_parameters>>);
INSTANTIATE_IMAGE_EFFECT("polar", SwiftUI::Layer, Mapped<Polar<false>>);
INSTANTIATE_IMAGE_EFFECT("polar_inverse", SwiftUI::Layer, Mapped<Polar<true>, metal_wrap_mode_code_periodic>);
INSTANTIATE_IMAGE_EFFECT("shake_warp", SwiftUI::Layer, Mapped<Shake>);
INSTANTIATE_IMAGE_EFFECT("ripple", SwiftUI::Layer, Ripple);
INSTANTIATE_IMAGE_EFFECT("displacement", SwiftUI::Layer, Mapped<Displacement>);
INSTANTIATE_IMAGE_EFFECT("emboss", SwiftUI::Layer, Emboss);
