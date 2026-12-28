#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct effect_scene_part {
    shading_camera_view view MEANING("Camera with y up, in meters. Its lens states the whole picture");
    packed_float2 corner MEANING("Pixel of the whole picture at the corner of this one");
    packed_float2 pitch MEANING("Pixels of the whole picture along one of this one");
    packed_float4 seen MEANING("First pixel and size of the piece of the whole picture whose light and depth a mirror or a drop shows");
} effect_scene_part;

static_assert(sizeof(effect_scene_part) == 192U && alignof(effect_scene_part) == 4U && __builtin_offsetof(effect_scene_part, corner) == 160U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::sampler scene_light(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);

// --- [TYPES] ---------------------------------------------------------------------------

struct Scene_picture {
    effect_scene_part part;
    float2 size MEANING("Pixels of this picture");
    float level MEANING("Height of the ground where no depth is given");
    metal::texture2d<float, metal::access::read> depth;
    metal::texture2d<float> light MEANING("Light of the seen piece with its smaller levels");
    metal::texture2d<float, metal::access::read> beyond MEANING("Depth of the seen piece");

    static auto stored(const metal::texture2d<float, metal::access::read> depths, const float2 at) -> uint2 {
        const uint2 extent = texture_extent(depths);
        return metal::min(uint2(metal::saturate(at) * float2(extent)), extent - 1U);
    }

    // --- [SURFACES]

    auto ray(const float2 position) const -> Ray { return world_ray(part.view, metal::fma(position, float2(part.pitch), float2(part.corner))); }

    auto pixel(const float2 position) const -> float {
        const float3 ahead = ray(position).direction;
        return metal::max(metal::distance(ray(position + float2(1.0F, 0.0F)).direction, ahead), metal::distance(ray(position + float2(0.0F, 1.0F)).direction, ahead));
    }

    auto distance(const Ray sight, const float2 position) const -> float {
        const float fallen = level - sight.origin.y;
        const auto leveled = [&] { return fallen * sight.direction.y > 0.0F ? fallen / sight.direction.y : INFINITY; };
        return metal::is_null_texture(depth) ? leveled() : shading::surface_distance(part.view, sight, depth, stored(depth, position / size));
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

    auto place(const Projected at) const -> float2 { return (at.point - float4(part.seen).xy) / float4(part.seen).zw; }

    static auto holds(const float2 place) -> bool { return present(place) && metal::all(place > 0.0F && place < 1.0F); }

    auto shown(const float2 place, const float angle, const float pixel) const -> float4 {
        const auto blurred = [&] {
            const float texel = pixel / part.pitch.x * part.seen.z / float(light.get_width());
            return light.sample(scene_light, place, metal::level(metal::log2(metal::max(angle / metal::max(texel, FLT_MIN), 1.0F))));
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

    const shading_camera_depth coding = picture.part.view.depth;
    const auto placed = [&](const float travelled) { return camera_pixel(picture.part.view, float4(point + heading * travelled, 1.0F)); };
    const auto surface = [&](const float2 place) { return coding(picture.beyond.read(Scene_picture::stored(picture.beyond, place)).x); };
    const float first = metal::max(2.0F * footprint, 0.01F);
    const float growth = metal::powr(reach / first, 1.0F / float(steps));
    const auto step = [&](const uint index, const Walk held) {
        const float travelled = first * metal::powr(growth, float(index));
        const Projected seen = placed(travelled);
        const float2 place = picture.place(seen);
        const bool visible = Scene_picture::holds(place);
        const float gap = visible ? seen.depth - surface(place) : -INFINITY;
        const bool met = gap > 0.0F && gap < metal::max(1.5F * (travelled - held.at), 0.05F);
        return Walk{met ? held.at : travelled, travelled, met, !visible};
    };
    const auto walked = [&] { return fold(Steps<most_steps>(steps), Walk{0.0F, 0.0F, false, false}, step, [](const Walk held) { return !held.met && !held.left; }); };
    const Walk walk = metal::is_null_texture(picture.beyond) ? Walk{0.0F, 0.0F, false, true} : walked();
    const auto struck = [&] {
        const float2 span = fold(Steps<halvings>(), float2(walk.before, walk.at), [&](const uint, const float2 held) {
            const float middle = 0.5F * (held.x + held.y);
            const Projected seen = placed(middle);
            return seen.depth > surface(picture.place(seen)) ? float2(held.x, middle) : float2(middle, held.y);
        });
        const Projected seen = placed(span.y);
        return picture.shown(picture.place(seen), cone * span.y / seen.depth, pixel).rgb;
    };
    const auto missed = [&] {
        const float2 place = picture.place(camera_pixel(picture.part.view, float4(heading, 0.0F)));
        const bool open = Scene_picture::holds(place) && (metal::is_null_texture(picture.beyond) || !metal::isfinite(surface(place)));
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
