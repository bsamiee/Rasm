#pragma once

#ifdef __METAL_VERSION__
#include "graphics/imaging/filters/blur.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::sampler scene_light(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto seen_wide(const metal::texture2d<float> picture, const metal::sampler by, const float2 place, const float texels, const uint reads = 32U) -> float4 {
    const uint last = picture.get_num_mip_levels() - 1U;
    const float held = metal::exp2(float(last));
    const auto read = [&](const float2 at) { return picture.sample(by, at, metal::level(metal::log2(metal::clamp(texels, 1.0F, held)))); };
    const auto gathered = [&] {
        const float2 deviation = 0.5F * metal::sqrt(texels * texels - held * held) / float2(texture_extent(picture));
        return blurs::gathered(read, place, metal::float2x2(float2(deviation.x, 0.0F), float2(0.0F, deviation.y)), reads, 0.0F);
    };
    return texels > held && metal::any(texture_extent(picture, last) > 1U) ? gathered() : read(place);
}

// --- [TYPES] ---------------------------------------------------------------------------

struct Scene_picture {
    shading_camera_view view MEANING("Camera of this picture, its lens sized to it");
    shading_camera_view seen MEANING("Camera of the picture whose light and depth a mirror or a drop shows, this one or the whole it is a tile of");
    float level MEANING("Height of the ground where no depth is given");
    metal::texture2d<float, metal::access::read> depth;
    metal::texture2d<float> light MEANING("Light of the seen picture with its smaller levels");
    metal::texture2d<float, metal::access::read> beyond MEANING("Depth of the seen picture");

    static auto stored(const metal::texture2d<float, metal::access::read> depths, const float2 at) -> uint2 { return texel_under(at, texture_extent(depths)); }

    // --- [SURFACES]

    auto ray(const float2 position) const -> Ray { return world_ray(view, position); }

    auto pixel(const float2 position) const -> float {
        const float3 ahead = ray(position).direction;
        return metal::max(metal::distance(ray(position + float2(1.0F, 0.0F)).direction, ahead), metal::distance(ray(position + float2(0.0F, 1.0F)).direction, ahead));
    }

    auto distance(const Ray sight, const float2 position) const -> float {
        const float fallen = level - sight.origin.y;
        const auto leveled = [&] { return fallen * sight.direction.y > 0.0F ? fallen / sight.direction.y : INFINITY; };
        return metal::is_null_texture(depth) ? leveled() : shading::surface_distance(view, sight, depth, stored(depth, position / extent_of(view.camera.lens)));
    }

    auto met(const float2 position) const -> float3 {
        const Ray sight = ray(position);
        return sight.origin + sight.direction * distance(sight, position);
    }

    auto normal(const float2 position, const float3 point, const float3 toward) const -> float3 {
        const auto edge = [&](const float2 step) {
            const float3 after = met(position + step) - point;
            const float3 before = point - met(position - step);
            const float ahead = present(after) ? metal::length_squared(after) : INFINITY;
            const float behind = present(before) ? metal::length_squared(before) : INFINITY;
            return metal::isfinite(metal::min(ahead, behind)) ? (ahead <= behind ? after : before) : float3(0.0F);
        };
        const float3 found = safe_normalize(metal::cross(edge(float2(0.0F, 1.0F)), edge(float2(1.0F, 0.0F))));
        return metal::all(found == 0.0F) ? float3(0.0F, 1.0F, 0.0F) : metal::faceforward(found, toward, found);
    }

    // --- [SEEN_LIGHT]

    auto place(const Projected at) const -> float2 { return at.point / extent_of(seen.camera.lens); }

    auto standing(const float2 place) const -> float { return seen.depth(beyond.read(stored(beyond, place)).x); }

    static auto holds(const float2 place) -> bool { return present(place) && metal::all(place > 0.0F && place < 1.0F); }

    auto shown(const float2 place, const float angle, const float pixel) const -> float4 {
        const auto blurred = [&] {
            const float texel = pixel * (seen.camera.lens.size.x / float(light.get_width())) / (view.camera.lens.size.x / float(view.camera.lens.width));
            return seen_wide(light, scene_light, place, angle / metal::max(texel, FLT_MIN));
        };
        return metal::is_null_texture(light) ? float4(0.0F) : blurred();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto reflected(const thread Scene_picture& picture,
    const constant metal_environment& around,
    const float3 point,
    const float3 heading,
    const float cone,
    const float pixel,
    const float footprint,
    const uint steps) -> float3 {
    constexpr uint most_steps = 128U;
    constexpr uint halvings = 5U;
    constexpr float reach = 200.0F;

    struct Walk {
        float before;
        float at;
        bool met;
        bool left;
    };

    const auto placed = [&](const float travelled) { return camera_pixel(picture.seen, float4(point + heading * travelled, 1.0F)); };
    const float first = metal::max(2.0F * footprint, 0.01F);
    const float growth = metal::powr(reach / first, 1.0F / float(steps));
    const auto step = [&](const uint index, const Walk held) {
        const float travelled = first * metal::powr(growth, float(index));
        const Projected reached = placed(travelled);
        const float2 place = picture.place(reached);
        const bool visible = Scene_picture::holds(place);
        const float gap = visible ? reached.depth - picture.standing(place) : -INFINITY;
        const bool met = gap > 0.0F && gap < metal::max(1.5F * (travelled - held.at), 0.05F);
        return Walk{met ? held.at : travelled, travelled, met, !visible};
    };
    const auto walked = [&] { return fold(Steps<most_steps>(steps), Walk{0.0F, 0.0F, false, false}, step, [](const Walk held) { return !held.met && !held.left; }); };
    const Walk walk = metal::is_null_texture(picture.beyond) ? Walk{0.0F, 0.0F, false, true} : walked();
    const auto struck = [&] {
        const float2 span = fold(Steps<halvings>(), float2(walk.before, walk.at), [&](const uint, const float2 held) {
            const float middle = 0.5F * (held.x + held.y);
            const Projected reached = placed(middle);
            return reached.depth > picture.standing(picture.place(reached)) ? float2(held.x, middle) : float2(middle, held.y);
        });
        const Projected reached = placed(span.y);
        return picture.shown(picture.place(reached), cone * span.y / reached.depth, pixel).rgb;
    };
    const auto missed = [&] {
        const float2 place = picture.place(camera_pixel(picture.seen, float4(heading, 0.0F)));
        const bool open = Scene_picture::holds(place) && (metal::is_null_texture(picture.beyond) || !metal::isfinite(picture.standing(place)));
        const auto past = [&] {
            constexpr float unknown = 32.0F;
            return metal::is_null_texture(around.radiance) ? picture.shown(present(place) ? place : float2(0.5F, 0.0F), metal::max(cone, unknown * pixel), pixel).rgb
                                                           : shading::Environment{around}.radiance(heading, M_PI_F * cone * cone);
        };
        return open ? picture.shown(place, cone, pixel).rgb : past();
    };
    return walk.met ? struck() : missed();
}

#endif
