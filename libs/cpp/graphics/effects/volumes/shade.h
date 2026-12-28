#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/camera.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/visibility.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Depth_shade {
    shading_camera_view view;
    metal::texture2d<float, metal::access::read> surfaces;
    float bias;

    auto operator()(const float3 point) const -> float {
        const auto compared = [&] {
            const Projected at = camera_pixel(view, float4(point, 1.0F));
            const float2 foot = at.point - 0.5F;
            const float2 phase = metal::fract(foot);
            const auto lit = [&](const uint corner) {
                const uint2 offset(corner & 1U, corner >> 1U);
                const int2 texel = int2(metal::floor(foot)) + int2(offset);
                const float2 share = metal::mix(1.0F - phase, phase, float2(offset));
                const bool inside = metal::all(texel >= 0 && texel < int2(texture_extent(surfaces)));
                return share.x * share.y * float(!inside || at.depth <= view.depth(surfaces.read(uint2(texel)).r) + bias);
            };
            const auto summed = [&](const auto... corner) { return (... + lit(corner)); };
            return present(at.point) ? summed(0U, 1U, 2U, 3U) : 1.0F;
        };
        return metal::is_null_texture(surfaces) ? 1.0F : compared();
    }
};

struct Scene_shade {
    shading_camera_view view;
    metal_contact_parameters contact;
    float reach;
    metal::texture2d<float, metal::access::read> surfaces;
    Depth_shade sunward;
    uint2 pixel;
    float draw;

    static constexpr constant uint most_steps = 128U;

    auto passed(const float3 point, const float3 toward, const float distance) const -> float {
        const auto read = [&](const uint2 at) { return shading::Blocker{view.depth(surfaces.read(at).r), 1.0F}; };
        const auto open = [&] { return 1.0F - shading::contact_occlusion<most_steps>(view, texture_extent(surfaces), pixel, contact, draw, point, toward * metal::min(distance, reach), read); };
        return metal::is_null_texture(surfaces) || reach <= 0.0F || contact.thickness <= contact.bias || contact.steps == 0U ? 1.0F : open();
    }

    auto sunned(const float3 point) const -> float { return sunward(point); }
};

#endif
