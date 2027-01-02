#pragma once

#ifdef __METAL_VERSION__
#include "data/parameters/parameter.h"
#include "graphics/imaging/filters/blur.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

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

    auto distance(const Ray sight, const float2 position) const -> float {
        const float fallen = level - sight.origin.y;
        const auto leveled = [&] { return fallen * sight.direction.y > 0.0F ? fallen / sight.direction.y : INFINITY; };
        return metal::is_null_texture(depth) ? leveled() : graphics::shading::surface_distance(view, sight, depth, stored(depth, position / extent_of(view.camera.lens)));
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

    auto shown(const float2 place, const float width, const float pixel) const -> float4;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto seen_wide(const metal::texture2d<float> picture, const metal::sampler by, const float2 place, const float texels, const uint reads = 32U) -> float4 {
    const uint last = picture.get_num_mip_levels() - 1U;
    const float held = metal::exp2(float(last));
    const auto read = [&](const float2 at) { return picture.sample(by, at, metal::level(metal::log2(metal::clamp(texels, 1.0F, held)))); };
    const auto gathered = [&] {
        const float2 deviation = 0.5F * metal::sqrt(texels * texels - held * held) / float2(texture_extent(picture));
        return graphics::imaging::gathered(read, place, metal::float2x2(float2(deviation.x, 0.0F), float2(0.0F, deviation.y)), reads, 0.0F);
    };
    return texels > held && metal::any(texture_extent(picture, last) > 1U) ? gathered() : read(place);
}

inline auto Scene_picture::shown(const float2 place, const float width, const float pixel) const -> float4 {
    const auto blurred = [&] {
        const float texel = pixel * (seen.camera.lens.size.x / float(light.get_width())) / (view.camera.lens.size.x / float(view.camera.lens.width));
        const float widest = float(metal::max(light.get_width(), light.get_height()));
        return seen_wide(light, edge_trilinear, place, safe_div(width, texel, width > 0.0F ? widest : 0.0F));
    };
    return metal::is_null_texture(light) ? float4(0.0F) : blurred();
}

static inline auto reflected(const Scene_picture& picture,
    const constant shading_light_environment& around,
    const float3 point,
    const float3 heading,
    const float cone,
    const float2 spread,
    const float footprint,
    const uint steps) -> float3 {
    constexpr uint most_steps = 128U;
    constexpr uint halvings = 5U;
    const auto placed = [&](const float travelled) { return camera_pixel(picture.seen, float4(point + heading * travelled, 1.0F)); };
    const shading_camera_pose camera = picture.seen.camera;
    const float from_eye = metal::length(camera_space(camera, float4(point, 1.0F)));
    const float first = metal::max(2.0F * footprint, FLT_EPSILON * from_eye);
    const auto across = [&] { return safe_div(metal::length(float2(camera.lens.size)), metal::length(camera_space(camera, float4(heading, 0.0F)).xy), depth_background_limit); };
    const float reach = camera.lens.kind == shading_camera_projection_orthographic ? across() : safe_div(from_eye, spread.y, depth_background_limit);
    const float growth = metal::powr(metal::max(metal::min(reach, depth_background_limit) / first, 1.0F), 1.0F / float(metal::max(steps, 2U) - 1U));
    const auto before = [&](const float travelled, const float) {
        const Projected reached = placed(travelled);
        const float2 place = picture.place(reached);
        const auto gap = [&] {
            const float behind = reached.depth - picture.standing(place);
            const float stride = travelled > first ? travelled * (1.0F - 1.0F / growth) : travelled;
            return behind < metal::max(1.5F * stride, footprint) ? -behind : INFINITY;
        };
        return Scene_picture::holds(place) ? gap() : NAN;
    };
    const Crossing<float> walk = first_crossing<halvings>(
        Steps<most_steps>(metal::is_null_texture(picture.beyond) ? 0U : steps),
        Crossing<float>{0.0F, 0.0F, INFINITY},
        [&](const uint index, const Crossing<float>) { return first * metal::powr(growth, float(index)); },
        before,
        [](const Crossing<float> held) { return !metal::isnan(held.read); });
    const auto struck = [&] {
        const Projected reached = placed(walk.at);
        return picture.shown(picture.place(reached), cone * walk.at, metal::fma(spread.y, reached.depth, spread.x)).rgb;
    };
    const auto missed = [&] {
        const float2 place = picture.place(camera_pixel(picture.seen, float4(heading, 0.0F)));
        const bool open = Scene_picture::holds(place) && (metal::is_null_texture(picture.beyond) || !metal::isfinite(picture.standing(place)));
        const auto past = [&] {
            const float unknown = metal::length(extent_of(camera.lens)) / float(steps);
            return metal::is_null_texture(around.radiance) ? picture.shown(present(place) ? place : float2(0.5F, 0.0F), metal::max(cone, unknown * spread.y), spread.y).rgb
                                                           : graphics::shading::Environment{around}.radiance(heading, M_PI_F * cone * cone);
        };
        return open ? picture.shown(place, cone, spread.y).rgb : past();
    };
    return walk.met ? struck() : missed();
}

#endif
