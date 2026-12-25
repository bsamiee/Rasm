#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/warp.h"
#include "graphics/imaging/warping/coordinate_maps.h"
#include "graphics/shading/color.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RESAMPLING]

template <metal_wrap_mode_code Across, metal_wrap_mode_code Down>
[[gnu::always_inline]] inline auto reframed(const Layer_site at, const float2 target, const float share, const float feather = 0.0F) -> half4 {
    const float2 extent = at.site.extent();
    const float2 from = at.site.position - at.site.bounds.xy;
    const float2 to = present(target) ? target - at.site.bounds.xy : from;
    const auto horizontal = [&] {
        const float move = to.x - from.x;
        return Across == metal_wrap_mode_code_periodic && share < 1.0F ? from.x + share * (move - extent.x * metal::rint(move / extent.x)) : metal::mix(from.x, to.x, share);
    };
    const auto wrapped = [](const metal_wrap_mode_code mode, const float coordinate, const float length) {
        return mode == metal_wrap_mode_code_clamp ? coordinate : folded(mode, coordinate, length, 0.0F).x;
    };
    const float2 position = float2(wrapped(Across, horizontal(), extent.x), wrapped(Down, metal::mix(from.y, to.y, share), extent.y));
    const float2 inset = metal::min(at.site.pixel * 0.5F, extent * 0.5F);
    const auto sample = [&](const float2 local) { return at.clamped(at.site.bounds.xy + metal::clamp(local, inset, extent - inset)); };
    const auto light = [&](const float2 local) { return at.site.linear(sample(local)); };
    const auto periodic = [&] {
        const float side = metal::min(position.x, extent.x - position.x);
        const float x = position.x < inset.x ? position.x : position.x - extent.x;
        return side < inset.x ? at.site.shown(metal::mix(light(float2(extent.x - inset.x, position.y)), light(float2(inset.x, position.y)), 0.5F + x / (2.0F * inset.x))) : sample(position);
    };
    return Across != metal_wrap_mode_code_periodic ? sample(position) : feather > 0.0F ? at.site.shown(polar_sample(position, extent.x, feather * share, light)) : periodic();
}

template <metal_wrap_mode_code Across, metal_wrap_mode_code Down>
[[gnu::always_inline]] inline auto reframed(const Layer_site at, const float3 target, const float share) -> half4 {
    return reframed<Across, Down>(at, target.xy, share, target.z);
}

static inline auto shifted(const Layer_site at, const float2 offset) -> Layer_site {
    const auto [bounds, position, pixel, encoding, color, colors, payload, image] = at.site;
    return {{bounds, position + offset, pixel, encoding, color, colors, payload, image}, at.layer};
}

template <typename Field, metal_wrap_mode_code Across = metal_wrap_mode_code_mirror, metal_wrap_mode_code Down = metal_wrap_mode_code_mirror>
struct Mapped {
    Field field;

    static constexpr constant float most_taps = 4.0F;

    auto moved(const Layer_site at, const float share) const -> half4 {
        const float pixel = at.site.pixel;
        const auto target = field(at);
        const auto spanned = [&](const float2 step) { return metal::length(field(shifted(at, step)).xy - target.xy) / pixel; };
        const auto averaged = [&](const uint2 taps) {
            const float4 light = fold(Steps<uint(most_taps * most_taps)>(taps.x * taps.y), float4(0.0F), [&](const uint index, const float4 held) {
                const Layer_site placed = shifted(at, pixel * ((float2(uint2(index % taps.x, index / taps.x)) + 0.5F) / float2(taps) - 0.5F));
                return held + at.site.linear(reframed<Across, Down>(placed, field(placed), share));
            });
            return at.site.shown(light / float(taps.x * taps.y));
        };
        const auto resampled = [&] {
            const float2 reach = share * float2(spanned(float2(pixel, 0.0F)), spanned(float2(0.0F, pixel)));
            const uint2 taps = present(reach) ? uint2(metal::clamp(metal::ceil(reach - 0.5F), 1.0F, most_taps)) : uint2(1U);
            return metal::any(taps > 1U) ? averaged(taps) : reframed<Across, Down>(at, target, share);
        };
        return share == 0.0F ? at.center() : resampled();
    }

    auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

template <typename Field, metal_wrap_mode_code Across, metal_wrap_mode_code Down>
[[gnu::always_inline]] inline auto drawn(const Mapped<Field, Across, Down> warp, const Layer_site at, const Blending_parameters blending, const float share) -> half4 {
    return joined(at, warp.moved(at, share), blending, 1.0F);
}

// --- [FIELDS]

struct Heat_haze {
    shader_heat_haze record;

    auto operator()(const Layer_site at) const -> float2 {
        const float side = metal::min(at.site.extent().x, at.site.extent().y);
        const float2 origin = swiftui_rect_center(at.site.bounds);
        const float2 amount = varied(record.amplitude, at.place(), [&] { return at.center(); }) * float2(1.0F, record.vertical);
        const float2 point = (at.site.position - origin) / side;
        const float2 shifted = turbulent(point, record.source, record.seed, amount);
        const float2 reach = metal::abs(amount);
        return at.site.position + side * metal::clamp(shifted - point, -reach, reach);
    }
};

struct Lens_warp {
    shader_lens_warp record;

    auto operator()(const Site at) const -> float2 {
        const float radius = metal::fast::length(at.half_size());
        const float2 point = float2(record.center) + (at.centered() / radius) * float2(record.scale);
        const float2 bent = record.inverse != 0U ? undistorted(record.lens, point) : distorted(record.lens, point);
        return swiftui_rect_center(at.bounds) + bent * radius;
    }
};

struct Planar {
    metal_packed_float4x4 homography;

    auto operator()(const Site at) const -> float2 {
        const float3 point = planar_point(transform(homography), at.uv());
        return at.bounds.xy + at.extent() * (point.z > 0.0F ? point.xy : at.uv());
    }
};

struct Panorama {
    shader_panorama record;

    auto operator()(const Site at) const -> float2 {
        const float2 from = extent_of(record.output);
        const float2 into = extent_of(record.input);
        const float2 point = reprojected(record.output, window_of(record.output), record.input, window_of(record.input), record.turn, at.uv() * from);
        return at.bounds.xy + at.extent() * point / into;
    }
};

struct Edge_curl {
    shader_edge_curl record;

    auto operator()(const Site at) const -> float2 {
        const float down = at.uv().y;
        const auto [top, bottom] = 1.0F - metal::smoothstep(0.0F, record.band, float2(down, 1.0F - down));
        return at.position + float2(at.centered().x * record.pinch * (top + bottom), record.curl * (top - bottom));
    }
};

struct Liquify {
    shader_liquify record;

    auto operator()(const Site at) const -> float2 {
        return brushed(at.position, at.bounds.xy + at.extent() * record.center, record.travel, record.radius, record.pressure, record.turn, record.falloff);
    }
};

struct Mesh_warp {
    shader_mesh_warp record;

    auto operator()(const Site at) const -> float2 {
        const float2 radial = at.centered();
        const float radius = metal::min(at.extent().x, at.extent().y) * 0.5F;
        const float weight = metal::saturate(1.0F - metal::length_squared(radial / radius));
        return swiftui_rect_center(at.bounds) + rotation(weight * record.twist) * radial * (1.0F + weight * record.bulge) + at.extent() * record.offset;
    }
};

template <typename Field>
struct Centered {
    float2 origin;

    auto operator()(const Site at) const -> float2 {
        const float2 center = at.bounds.xy + at.extent() * origin;
        const float side = metal::min(at.extent().x, at.extent().y);
        return center + side * displaced((at.position - center) / side, *at.items<Field>());
    }
};

template <bool Inverse>
struct Polar {
    float3 record;

    auto operator()(const Site at) const -> float3 { return float3(at.bounds.xy + polar_point(at.position - at.bounds.xy, at.extent(), record.xy, Inverse), record.z); }
};

struct Shake {
    float time;

    auto operator()(const Site at) const -> float2 { return at.bounds.xy + shaken_point(at.position - at.bounds.xy, at.extent(), *at.items<Pose_shake_parameters>(), time); }
};

struct Displacement {
    shader_displacement record;

    auto operator()(const Layer_site at) const -> float2 {
        const auto height = [&](const float2 point) __attribute__((always_inline)) {
            const auto color = [&] { return at.clamped(point); };
            const Coverage_place place{at.site.bounds, point, at.site.pixel, at.site.encoding, at.site.image};
            return record.photographic != 0U ? straight_luma(at.site.linear(color())) : covered(record.map, place, color);
        };
        const float2 slope = relief_slope(height, at.site.position, record.radius) / 8.0F;
        return at.site.position + metal::clamp(slope, -1.0F, 1.0F) * record.strength;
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
        const half4 color = reframed<metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp>(at, at.site.position - ripple.xy, share);
        return lit_surface(at.site.encoding, color, float3(share * ripple.z));
    }

    auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

[[gnu::always_inline]] inline auto drawn(const Ripple ripple, const Layer_site at, const Blending_parameters blending, const float share) -> half4 {
    return joined(at, share == 0.0F ? at.center() : ripple.moved(at, share), blending, 1.0F);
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
