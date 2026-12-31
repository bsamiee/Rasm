#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#include "exposure.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_motion_blur_tap_limit = 256, imaging_motion_tile_limit = 64, imaging_motion_neighbor_limit = 32, imaging_motion_choice_limit = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(motion) imaging_motion_blur {
    imaging_shutter shutter;
    shading_motion_field motion MEANING("How the picture of motion states it. What the poses of the camera state is left out of it");
    shading_camera_depth depth MEANING("How the picture of depth stores it");
    packed_float2 light PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shares of the light at which this picture starts and stops standing for the scene. 0 and 1 where it stands for the whole exposure");
    float discontinuity PARAMETER(parameter_unit_meter, 0.0F, 1.0e+9F, "Distance between surfaces that hide one another") USUAL(0.05F, 2.0F);
    float reach PARAMETER(parameter_unit_short_side, 0.0F, __FLT_MAX__, "Farthest a point is followed from its pictured place, at most 2,048 pixels") USUAL(0.02F, 0.5F);
    uint32_t taps PARAMETER(parameter_unit_one, 1, imaging_motion_blur_tap_limit, "Most moments of the exposure a pixel looks at") USUAL(16, 64);
    uint32_t poses MEANING("Places of the camera, spread evenly over the seconds this picture stands for. 0 for one that stands still, or whose motion the picture of motion holds");
    shading_random_seed seed MEANING("Noise between the moments. Its draw is the number of the frame");
} imaging_motion_blur;

typedef struct imaging_motion_tiles {
    packed_float2 span MEANING("First and last second a point is followed, from the moment of the picture");
    float reach MEANING("Farthest a point is followed, in pixels");
    uint32_t tile MEANING("Side of a tile in pixels");
    uint32_t width MEANING("Pixels of the picture");
    uint32_t height;
    shading_kernel_origin origin MEANING("First pixel of the picture in the whole one, whose tiles count from its own corner");
    shading_kernel_origin whole MEANING("Pixels of the whole picture");

#ifdef __METAL_VERSION__
    auto before() const -> uint2 { return uint2(origin.x, origin.y) % tile; }
#endif
} imaging_motion_tiles;

static_assert(sizeof(imaging_motion_blur) == 108U && alignof(imaging_motion_blur) == 4U && sizeof(imaging_motion_tiles) == 40U && alignof(imaging_motion_tiles) == 4U);
static_assert(__builtin_offsetof(imaging_motion_blur, motion) == 24U && __builtin_offsetof(imaging_motion_blur, light) == 72U && __builtin_offsetof(imaging_motion_blur, seed) == 96U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) imaging_motion_blur_role : uint32_t {
    imaging_motion_blur_role_scene MEANING("Linear light, premultiplied"),
    imaging_motion_blur_role_motion MEANING("Picture of motion, of any size. Without one only the camera moves"),
    imaging_motion_blur_role_depth MEANING("Distance along the view to each surface, which says what hides what. Without one all lies at one distance"),
    imaging_motion_blur_role_behind MEANING("Picture this operation made of what the scene hides. The alpha of the scene is then the share of a pixel it holds"),
    imaging_motion_blur_role_exposed MEANING("Finished picture of the part of the exposure before this one, read where the light of this one starts above 0"),
    imaging_motion_blur_role_picture MEANING("The finished picture, the mean over the exposure so far")
} imaging_motion_blur_role;

typedef struct imaging_motion_blur_scene {
    imaging_motion_blur blur;
    const packed_float4x4* _Nullable poses
        MEANING("Each takes a pixel of the finished picture to the place in the scene's picture the camera sees there at that moment, for row vectors. Both count over the whole picture");
    shading_kernel_origin origin SUPPLIED("First pixel of the picture in the whole one, for a part of it");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole picture, by whose short side the reach counts. 0 where the picture is all of it");
} imaging_motion_blur_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline imaging_motion_tiles imaging_motion_tiled(const packed_float2 span, const float reach, const uint32_t width, const uint32_t height) {
    const float wanted = 0.125F * reach;
    const uint32_t tile = wanted <= 8.0F ? 8U : wanted < STATIC_CAST(float, imaging_motion_tile_limit) ? STATIC_CAST(uint32_t, __builtin_ceilf(wanted)) : imaging_motion_tile_limit;
    const float limit = STATIC_CAST(float, imaging_motion_neighbor_limit* tile);
    const imaging_motion_tiles tiles = {
        .span = span, .reach = reach < limit ? reach : limit, .tile = tile, .width = width, .height = height, .origin = {.x = 0U, .y = 0U}, .whole = {.x = width, .y = height}
    };
    return tiles;
}

static inline packed_float4x4 imaging_camera_turned(const shading_camera_lens lens, const packed_quaternion turn) {
    const packed_float3 right = {1.0F - 2.0F * (turn.y * turn.y + turn.z * turn.z), 2.0F * (turn.x * turn.y + turn.z * turn.w), 2.0F * (turn.x * turn.z - turn.y * turn.w)};
    const packed_float3 up = {2.0F * (turn.x * turn.y - turn.z * turn.w), 1.0F - 2.0F * (turn.x * turn.x + turn.z * turn.z), 2.0F * (turn.y * turn.z + turn.x * turn.w)};
    const packed_float3 back = {2.0F * (turn.x * turn.z + turn.y * turn.w), 2.0F * (turn.y * turn.z - turn.x * turn.w), 1.0F - 2.0F * (turn.x * turn.x + turn.y * turn.y)};
    const packed_float2 step = {lens.size.x / STATIC_CAST(float, lens.width), lens.size.y / STATIC_CAST(float, lens.height)};
    const packed_float2 corner = {lens.center.x - 0.5F * lens.size.x, lens.center.y + 0.5F * lens.size.y};
    const packed_float3 first = {corner.x * right.x + corner.y * up.x - back.x, corner.x * right.y + corner.y * up.y - back.y, corner.x * right.z + corner.y * up.z - back.z};
    const packed_float4x4 pose = {
        .rows = {
            {right.x + corner.x * right.z, -(right.y + corner.y * right.z) * step.x / step.y, 0.0F, -step.x * right.z},
            {-(up.x + corner.x * up.z) * step.y / step.x, up.y + corner.y * up.z, 0.0F, step.y * up.z},
            {0.0F, 0.0F, 1.0F, 0.0F},
            {(first.x + corner.x * first.z) / step.x, -(first.y + corner.y * first.z) / step.y, 0.0F, -first.z}
        }
    };
    return pose;
}

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Passes that expose a picture while the camera and what it sees move") size_t imaging_motion_blur_plan(
    const imaging_motion_blur_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#else

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LIGHT]

struct Moved_light {
    float4 light;
    float share;
    float distance;

    auto over(const Moved_light other, const float discontinuity) const -> Moved_light {
#pragma METAL fp math_mode(safe)
        const bool hidden = distance - other.distance > discontinuity;
        const Moved_light front = hidden ? other : *this;
        const Moved_light back = hidden ? *this : other;
        const float rest = 1.0F - front.share;
        return {front.light + rest * back.light, front.share + rest * back.share, front.share > 0.5F ? front.distance : back.distance};
    }
};

// --- [DEPTH]

struct Flat_depth {
    auto operator()(const float2) const -> float { return 0.0F; }
};

struct Stored_depth {
    metal::texture2d<float, metal::access::read> picture;
    shading_camera_depth coding;

    auto operator()(const float2 at) const -> float { return metal::is_null_texture(picture) ? 0.0F : coding(clamped(picture, int2(at)).r); }
};

// --- [TRACES]

template <typename Depth>
struct Moving_picture {
    metal::texture2d<float> source;
    graphics::shading::Motion_reader motion;
    metal::texture2d<float, metal::access::read> choices;
    Depth depth;
    imaging_motion_tiles tiles;
    float discontinuity;

    struct Trace {
        float2 place;
        float2 miss;
        float2 step;
        float confidence;
    };

    auto velocity(const float2 at) const -> graphics::shading::Motion {
        const graphics::shading::Motion found = motion(at, 1.0F);
        const float farthest = metal::length(found.offset) * metal::max(-tiles.span.x, tiles.span.y);
        return {found.offset * metal::min(tiles.reach / metal::max(farthest, FLT_MIN), 1.0F), found.confidence, found.recession};
    }

    template <typename State, typename Step>
    [[gnu::always_inline]] auto alternatives(const float2 at, const State start, const Step step) const -> State {
        const auto stored = [&] {
            constexpr uint pairs = uint(imaging_motion_choice_limit) / 2U;
            const uint2 cells = texture_extent(choices) / uint2(1U, pairs);
            const uint2 cell = metal::min((uint2(metal::max(at, 0.0F)) + tiles.before()) / tiles.tile, cells - 1U);
            return fold(Steps<pairs>(), start, [&](const uint index, const State held) {
                const float4 pair = choices.read(cell + uint2(0U, cells.y * index));
                return step(step(held, pair.xy), pair.zw);
            });
        };
        return metal::is_null_texture(choices) ? start : stored();
    }

    auto longest(const float2 at, const float2 own) const -> float {
        const float speed = alternatives(at, metal::length(own), [](const float held, const float2 other) { return metal::precise::fmax(held, metal::length(other)); });
        return speed * (tiles.span.y - tiles.span.x);
    }

    auto landed(const float2 at, const float2 followed, const float when) const -> Moved_light {
#pragma METAL fp math_mode(safe)
        constexpr float settled = 0.25F;
        const auto refined = [&](const uint round, const Trace held) {
            const float2 place = held.place + held.step;
            const graphics::shading::Motion found = velocity(place);
            const float2 miss = at - when * found.offset - place;
            const float2 turn = miss - held.miss;
            const float2 secant = -(rotation(miss) * (held.step * rotation(turn))) / metal::length_squared(turn);
            return Trace{place, miss, round > 0U && metal::length(secant) < 4.0F * metal::length(miss) ? secant : miss, found.confidence};
        };
        const Trace trace = fold(Steps<3U>(), Trace{at, float2(INFINITY), -when * followed, 0.0F}, refined, [](const Trace held) { return metal::length(held.miss) > settled; });
        const float share = trace.confidence * (1.0F - metal::smoothstep(0.5F, 1.5F, metal::length(trace.miss)));
        return share > 0.0F ? Moved_light{share * source.sample(edge_linear, trace.place), share, depth(trace.place)} : Moved_light{float4(0.0F), 0.0F, INFINITY};
    }

    auto seen(const float2 at, const float2 own, const float when) const -> Moved_light {
        constexpr float apart = 0.5F;
        return alternatives(at, landed(at, own, when), [&](const Moved_light held, const float2 other) {
            return metal::distance(other, own) * metal::abs(when) > apart ? held.over(landed(at, other, when), discontinuity) : held;
        });
    }

    auto uncovered(const float2 at, const float2 own, const float when) const -> float4 {
#pragma METAL fp math_mode(safe)
        const float2 beside = at - when * own;
        return source.sample(edge_linear, depth(at) - depth(beside) > discontinuity ? at : beside);
    }
};

#endif
