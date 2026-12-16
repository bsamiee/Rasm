#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/warp.h"
#include "graphics/shading/color.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Brush : uint { push, pinch, twirl };

// --- [MODELS] --------------------------------------------------------------------------

// --- [DISTORTIONS]

struct Heat_haze {
    shader_heat_haze record;

    auto operator()(const Site at) const -> float2 {
        const float2 cell = at.uv() * record.frequency;
        const float sway = gradient_noise(cell + float2(0.0F, record.rise), record.seed);
        const float bob = gradient_noise(cell + float2(31.7F, record.rise * 1.13F), record.seed + 3U);
        return at.position + float2(sway, bob) * record.amplitude;
    }
};

struct Lens_warp {
    shader_lens_warp record;

    auto operator()(const Site at) const -> float2 {
        const float reach = metal::max(metal::length(at.half_size()), 1.0F);
        const float2 bent = distorted({record.k1, record.k2, record.p1, record.p2, record.k3, INFINITY}, at.centered() / reach);
        return swiftui_rect_center(at.bounds) + bent * (reach * record.zoom);
    }
};

struct Projection_warp {
    shader_projection_warp record;

    auto operator()(const Site at) const -> float2 {
        const float depth = metal::max(1.0F + metal::dot(at.uv() - 0.5F, record.tilt), 0.2F);
        return swiftui_rect_center(at.bounds) + at.centered() / (depth * record.zoom);
    }
};

struct Edge_curl {
    shader_edge_curl record;

    auto operator()(const Site at) const -> float2 {
        const float down = at.uv().y;
        const auto [top, bottom] = 1.0F - metal::smoothstep(0.0F, record.band, float2(down, 1.0F - down));
        return at.position + record.curl * float2(at.centered().x * metal::copysign(0.015F, record.curl) * (top + bottom), top - bottom);
    }
};

template <Brush Mode>
struct Liquify_brush {
    shader_liquify record;

    auto operator()(const Site at) const -> float2 {
        const float2 delta = at.position - at.bounds.xy - at.bounds.zw * record.center;
        const float falloff = metal::max(1.0F - metal::length(delta) / record.radius, 0.0F);
        const float pull = falloff * falloff * record.strength;
        const auto moved = [&]() -> float2 {
            switch (Mode) {
            case Brush::push:
                return -pull * record.motion;
            case Brush::pinch:
                return -0.5F * pull * delta;
            case Brush::twirl:
                return rotation(pull) * delta - delta;
            }
        };
        return at.position + moved();
    }
};

struct Wave_warp {
    shader_wave_warp record;

    auto operator()(const Site at) const -> float2 {
        const float2 radial = at.uv() - 0.5F;
        const float reach = metal::length(radial);
        return at.position + safe_normalize(radial) * (record.amplitude * metal::exp(-reach * record.damping) * metal::cos(reach * record.frequency * math_tau - record.phase));
    }
};

struct Mesh_warp {
    shader_mesh_warp record;

    auto operator()(const Site at) const -> float2 {
        const float2 centered = at.uv() - 0.5F;
        const auto [bulge, twist] = float2(record.bulge, record.twist) * (1.0F - metal::saturate(metal::length_squared(centered) * float2(4.0F, 2.0F)));
        return swiftui_rect_center(at.bounds) + (rotation(twist) * centered * (1.0F + bulge) + record.offset) * at.bounds.zw;
    }
};

// --- [LAYERS]

struct Ripple {
    shader_ripple record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 position = at.site.position - at.site.bounds.xy;
        const auto waved = [&](const shader_ripple_wave wave) {
            const float2 delta = position - wave.origin;
            const float lag = metal::length(delta) - wave.speed * wave.elapsed;
            const float ring = wave.elapsed > 0.0F ? metal::exp(-metal::abs(lag) * wave.decay) : 0.0F;
            const auto [crest, slope] = bearing(lag * wave.frequency);
            return ring * float3(safe_normalize(delta) * (wave.amplitude * slope), wave.crest * metal::max(crest, 0.0F));
        };
        const auto summed = [&](const auto& self, const float3 sum, const uint index) -> float3 { return index < record.count ? self(self, sum + waved(record.waves[index]), index + 1U) : sum; };
        const float3 ripple = summed(summed, float3(0.0F), 0U);
        return screen_surface(at.tap(-ripple.xy), half3(half(ripple.z)));
    }
};

struct Displacement {
    shader_displacement record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 slope = central_difference([&](const float2 offset) { return float(rec709_luma(at.tap(offset).rgb)); }, float2(0.0F), 1.0F);
        return at.tap(metal::clamp(slope, -1.0F, 1.0F) * record.strength);
    }
};

struct Emboss {
    shader_emboss record;

    auto operator()(const Layer_site at) const -> half4 {
        return map_straight(at.center(), [&](const half3 rgb) {
            const half relief = half(record.strength) * (straight_luma(at.tap(record.facing)) - straight_luma(at.tap(-record.facing)));
            return metal::saturate(metal::mix(rgb, 0.5H, half(record.gray)) + relief);
        });
    }
};

struct Pixel_sort {
    shader_pixel_sort record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const auto level = [](const half4 color) { return float(straight_luma(color)); };
        const auto spanned = [&](const half4 color) { return color.a > 0.0H && level(color) >= record.low && level(color) <= record.high; };
        const auto ordered = [&](const auto... index) {
            constexpr uint slots = sizeof...(index);
            const uint selected = metal::min(uint(metal::fract(metal::dot(at.site.position - at.site.bounds.xy, record.axis) / record.pitch) * float(slots)), slots - 1U);
            const metal::array<half4, slots> samples = {(index == selected ? center : at.tap(record.axis * (record.pitch / float(slots) * (float(index) - float(selected)))))...};
            const uint inside = (... | (uint(spanned(samples[index])) << index));
            const uint before = metal::clz(~(inside << (slots - selected) << (32U - slots)));
            const uint through = selected + metal::ctz(~(inside >> selected));
            const metal::array<float, slots> levels = {level(samples[index])...};
            const auto held = [&](const uint slot) { return slot >= selected - before && slot < through; };
            const auto precedes = [&](const uint slot, const uint pivot) { return held(slot) && (levels[slot] < levels[pivot] || (levels[slot] == levels[pivot] && slot < pivot)); };
            const auto rank = [&](const uint pivot) { return (... + uint(precedes(index, pivot))); };
            return (... + (held(index) && rank(index) == before ? samples[index] : half4(0.0H)));
        };
        return spanned(center) ? ordered(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U) : center;
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

INSTANTIATE_EFFECT("heat_haze", layer_effect, Warped<Heat_haze>);
INSTANTIATE_EFFECT("lens_warp", layer_effect, Warped<Lens_warp>);
INSTANTIATE_EFFECT("projection_warp", layer_effect, Warped<Projection_warp>);
INSTANTIATE_EFFECT("edge_curl", layer_effect, Warped<Edge_curl>);
INSTANTIATE_EFFECT("liquify_push", layer_effect, Warped<Liquify_brush<Brush::push>>);
INSTANTIATE_EFFECT("liquify_pinch", layer_effect, Warped<Liquify_brush<Brush::pinch>>);
INSTANTIATE_EFFECT("liquify_twirl", layer_effect, Warped<Liquify_brush<Brush::twirl>>);
INSTANTIATE_EFFECT("wave_warp", layer_effect, Warped<Wave_warp>);
INSTANTIATE_EFFECT("mesh_warp", layer_effect, Warped<Mesh_warp>);
INSTANTIATE_EFFECT("ripple", layer_effect, Ripple);
INSTANTIATE_EFFECT("displacement", layer_effect, Displacement);
INSTANTIATE_EFFECT("emboss", layer_effect, Emboss);
INSTANTIATE_EFFECT("pixel_sort", layer_effect, Pixel_sort);

// --- [TEXTURES]

INSTANTIATE_KERNEL("image_heat_haze", image_effect, Warped<Heat_haze>);
INSTANTIATE_KERNEL("image_lens_warp", image_effect, Warped<Lens_warp>);
INSTANTIATE_KERNEL("image_projection_warp", image_effect, Warped<Projection_warp>);
INSTANTIATE_KERNEL("image_edge_curl", image_effect, Warped<Edge_curl>);
INSTANTIATE_KERNEL("image_liquify_push", image_effect, Warped<Liquify_brush<Brush::push>>);
INSTANTIATE_KERNEL("image_liquify_pinch", image_effect, Warped<Liquify_brush<Brush::pinch>>);
INSTANTIATE_KERNEL("image_liquify_twirl", image_effect, Warped<Liquify_brush<Brush::twirl>>);
INSTANTIATE_KERNEL("image_wave_warp", image_effect, Warped<Wave_warp>);
INSTANTIATE_KERNEL("image_mesh_warp", image_effect, Warped<Mesh_warp>);
INSTANTIATE_KERNEL("image_ripple", image_effect, Ripple);
INSTANTIATE_KERNEL("image_displacement", image_effect, Displacement);
INSTANTIATE_KERNEL("image_emboss", image_effect, Emboss);
INSTANTIATE_KERNEL("image_pixel_sort", image_effect, Pixel_sort);
