#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "scene.h"

// --- [TYPES] ---------------------------------------------------------------------------

[[gnu::noinline]] static auto decoded(const float4 texel, const metal_pixel_encoding stored) -> float4 { return display_decoded(texel, stored); }

struct Picture {
    metal::texture2d<float> image;
    metal_pixel_encoding stored;
    float4 surround;
    float2 scale;
    bool manual;
    bool mirrored;
    bool windowed = false;

    static auto fitted(const metal::texture2d<float> image, const metal_pixel_encoding stored, const effect_transition_scene& scene, const float2 extent, const bool manual) -> Picture {
        const float2 size = metal::is_null_texture(image) ? extent : float2(texture_extent(image));
        return {image, stored, scene.frame.surround, fitted_scale(scene.frame.fit, extent, size), manual, scene.frame.mirrored != 0U, scene.frame.window[2] > 0.0F};
    }

    auto placed(const float2 uv) const -> float2 { return float2(mirrored ? 1.0F - uv.x : uv.x, uv.y); }

    auto sampled(const float2 at, const metal::float2x2 steps) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
        const bool software = manual || stored.encoding.transfer != shading_color_transfer_linear || stored.alpha == metal_pixel_alpha_straight;
        const float2 size = float2(texture_extent(image));
        const auto decode = [&](const float4 texel) { return decoded(texel, stored); };
        const auto gathered = [&] { return anisotropic(image, at * size, metal::float2x2(steps[0] * size, steps[1] * size), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, decode); };
        return software ? gathered() : decode(image.sample(linear, at, metal::gradient2d(steps[0], steps[1])));
    }

    [[gnu::noinline]] auto operator()(const float2 uv, const metal::float2x2 steps = metal::float2x2(0.0F)) const -> float4 {
        const float2 held = metal::saturate(uv);
        const float2 at = metal::fma(placed(held) - 0.5F, scale, float2(0.5F));
        const bool absent = metal::is_null_texture(image) || (windowed && metal::any(held != uv));
        const bool inside = !absent && present(uv) && metal::all(at == metal::saturate(at));
        return inside ? sampled(at, metal::float2x2(steps[0] * scale, steps[1] * scale)) : absent ? float4(0.0F) : surround;
    }

    auto value(const float2 uv, const bool smooth = true) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest);
        const float2 at = placed(uv);
        const auto filled = [&] { return manual ? bilinear(image, at * float2(texture_extent(image))) : image.sample(linear, at); };
        return metal::is_null_texture(image) ? float4(0.0F) : smooth ? filled() : image.sample(nearest, at);
    }

    auto endpoint(const uint2 at, const Transition_location place, const metal_pixel_encoding output) const -> float4 {
        const auto kept = [&] {
            const float4 texel = image.read(at);
            const bool same = stored.encoding == output.encoding && stored.alpha == output.alpha;
            const bool straight = stored.alpha == metal_pixel_alpha_straight && output.alpha == metal_pixel_alpha_straight;
            return same       ? float4(texel.rgb, output.alpha == metal_pixel_alpha_opaque ? 1.0F : texel.a)
                   : straight ? float4(display_encoded(display_decoded(texel.rgb, stored.encoding), output.encoding), texel.a)
                              : display_encoded(display_decoded(texel, stored), output);
        };
        const bool aligned = !windowed && !metal::is_null_texture(image) && metal::all(float2(texture_extent(image)) == place.extent);
        return aligned ? kept() : display_encoded((*this)(place.uv), output);
    }
};

struct Picture_pair {
    Picture first;
    Picture second;
    shading::Motion_reader forward;
    shading::Motion_reader backward;
    Picture first_depth;
    Picture second_depth;
    Picture guide;
    float2 extent;

    auto motion(const float2 uv, const bool incoming = false, const float moment = 0.0F) const -> float3 {
        const float way = incoming ? -1.0F : 1.0F;
        const shading::Motion_reader own = incoming ? backward : forward;
        const shading::Motion_reader other = incoming ? forward : backward;
        const float2 at = first.placed(uv) * extent;
        const shading::Motion found = metal::is_null_texture(own.picture) ? other(at, way, way * (moment - 1.0F)) : own(at, way, way * moment);
        return float3(found.offset / extent * float2(first.mirrored ? -1.0F : 1.0F, 1.0F), found.confidence);
    }

    auto depth(const float2 uv, const bool incoming) const -> float { return (incoming ? second_depth : first_depth).value(uv, false).x; }

    auto guided(const float2 light, const float2 uv) const -> float {
        const auto lit = [&] { return (srgb_encoded(float3(luminance(first(uv)))).x - light.x) / (light.y - light.x); };
        return metal::saturate(light.x != light.y ? lit() : guide.value(guide.placed(uv)).r);
    }
};

struct Transition_textures {
    metal::texture2d<float, metal::access::write> output [[texture(0)]];
    metal::texture2d<float> first [[texture(1)]];
    metal::texture2d<float> second [[texture(2)]];
    metal::texture2d<float> forward [[texture(3)]];
    metal::texture2d<float> backward [[texture(4)]];
    metal::texture2d<float> first_depth [[texture(5)]];
    metal::texture2d<float> second_depth [[texture(6)]];
    metal::texture2d<float> guide [[texture(7)]];

    auto extent() const -> float2 { return float2(output.get_width(), output.get_height()); }

    auto location(const uint2 pixel, const effect_transition_scene& scene) const -> Transition_location {
        const float4 stated(scene.frame.window);
        const float4 window = stated.z > 0.0F ? stated : float4(0.0F, 0.0F, 1.0F, 1.0F);
        const float2 seen = ((float2(pixel) + 0.5F) / extent() - window.xy) / window.zw;
        return located(scene, {.uv = float2(scene.frame.mirrored != 0U ? 1.0F - seen.x : seen.x, seen.y), .extent = extent() * window.zw});
    }

    [[gnu::always_inline]] auto pictures(const effect_transition_scene& scene, const bool manual, const float2 size) const -> Picture_pair {
        const auto picture = [&](const metal::texture2d<float> image, const metal_pixel_encoding stored = {}) { return Picture::fitted(image, stored, scene, size, manual); };
        return {
            picture(first, scene.frame.source),
            picture(second, scene.frame.destination),
            shading::Motion_reader::over(forward, scene.motion, size),
            shading::Motion_reader::over(backward, scene.returning, size),
            picture(first_depth),
            picture(second_depth),
            picture(guide),
            size
        };
    }

    [[gnu::always_inline]] auto pictures(const effect_transition_scene& scene, const bool manual) const -> Picture_pair { return pictures(scene, manual, location(uint2(0U), scene).extent); }

    template <typename Geometry, typename Pictures>
    [[gnu::always_inline]] auto sampled(const uint2 pixel, const effect_transition_scene& scene, const Geometry& geometry, const Pictures pictures) const -> float4 {
        const Transition_location at = location(pixel, scene);
        const auto endpoint = [&](const bool incoming) { return (incoming ? pictures.second : pictures.first).endpoint(pixel, at, metal_pixel_encoding(scene.frame.output)); };
        return transition_between(scene.timing.progress, endpoint, [&] { return display_encoded(transition_drawn(scene, geometry, at, pictures), scene.frame.output); });
    }
};

#endif
