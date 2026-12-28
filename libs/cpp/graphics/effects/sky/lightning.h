#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/shapes.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/light/sources.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_lightning_fork_limit = 63, effect_lightning_stroke_limit = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct SUBJECT(form) effect_lightning_channel {
    float width PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of the bright core, for a way that states none") USUAL(0.02F, 2.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which that width differs along the way");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of a fork over that of the channel it leaves");
    uint32_t forks PARAMETER(parameter_unit_one, 0, effect_lightning_fork_limit, "Most forks. The first seven leave the channel, the others leave those") USUAL(0, 31);
    float chance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those forks that grow");
    float fork_length PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Length of a fork over that of the channel it leaves") USUAL(0.1F, 0.8F);
    float spread PARAMETER(parameter_unit_radian, 0.0F, 3.14159265F, "Mean angle by which a fork turns off its channel. A short one turns up to half as far again, a long one half as far")
        USUAL(0.2F, 1.0F);
    float speed PARAMETER(parameter_unit_meter_per_second, 0.0F, INFINITY, "Speed at which the leader feels its way. 0 keeps the arrivals the way states") USUAL(0.0F, 1.0e+6F);
    field_branch_bends bends MEANING("Bends of the way. A fork takes two halvings less");
} effect_lightning_channel;

typedef struct SUBJECT(motion) effect_lightning_flash {
    uint32_t strokes PARAMETER(parameter_unit_one, 1, effect_lightning_stroke_limit, "Times it strikes down the same channel") USUAL(1, 6);
    float pause PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time from one stroke to the next") USUAL(0.02F, 0.4F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Spread of those times and of the light of each stroke, as an exponent. 0 repeats them alike") USUAL(0.0F, 1.0F);
    float decay PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time in which the light of a stroke falls to 1/e") USUAL(0.001F, 0.2F);
    float repeat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of each stroke over that of the one before it") USUAL(0.4F, 1.0F);
    float afterglow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the channel keeps after a stroke, over that of the stroke") USUAL(0.0F, 0.3F);
    float cooling PARAMETER(parameter_unit_second, 0.0F, 60.0F, "Time in which that light falls to 1/e") USUAL(0.02F, 1.0F);
    float leader PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of the leader on its way over that of the first stroke") USUAL(0.0F, 0.1F);
    float forks PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of a fork where it leaves over that of the channel. It fades toward the tip, and forks shine in the first stroke alone")
        USUAL(0.2F, 1.0F);
} effect_lightning_flash;

typedef struct SUBJECT(light) effect_lightning_gas {
    packed_float3 core TINT("Color of the core at the peak of a stroke");
    packed_float3 halo TINT("Color of the light around it");
    packed_float3 cooling TINT("Color of the channel as it cools");
} effect_lightning_gas;

typedef struct effect_lightning_drawing {
    shading_camera_view view;
    packed_float3 core MEANING("Light of the core now, on the way to the target, then on the forks")[2];
    packed_float3 halo[2];
    float glow MEANING("Light at the edge of the core over that of the core");
    float extinction MEANING("Share of that light the air takes over each meter");
    float support MEANING("Distance from the core at which its light ends");
    float front MEANING("Seconds of growth shown. Places that arrive later are dark");
    float brightening MEANING("Factor on the light of the picture");
    float widest MEANING("Radius at which a fork shines in full. A thinner place gives less");
    uint32_t tree_bytes MEANING("Bytes of the field_tree behind this record. A field_branch_station for each of its waypoints comes after");
    shading_color_encoding source;
    shading_color_encoding destination;
} effect_lightning_drawing;

static_assert(sizeof(effect_lightning_channel) == 72U && alignof(effect_lightning_channel) == 4U && __builtin_offsetof(effect_lightning_channel, bends) == 32U);
static_assert(sizeof(effect_lightning_flash) == 36U && sizeof(effect_lightning_gas) == 36U);
static_assert(sizeof(effect_lightning_drawing) == 244U && alignof(effect_lightning_drawing) == 4U && __builtin_offsetof(effect_lightning_drawing, glow) == 208U);

#ifndef __METAL_VERSION__

typedef struct SUBJECT(form) effect_lightning {
    const field_branch_station* _Nullable way MEANING("Places the bolt runs through, first the start and last the target. Two throw it at a target, those of a stroke run it along that stroke. It "
                                                      "strays between them, more the farther apart they lie");
    size_t way_count;
    effect_lightning_channel channel;
    effect_lightning_flash flash;
    effect_lightning_gas gas;
    float light PARAMETER(parameter_unit_watt_per_square_meter_steradian, 0.0F, INFINITY, "Light of the core at the peak of the first stroke, in the light of the picture") USUAL(1.0F, 1000.0F);
    float glow PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Light at the edge of the core over that of the core, 0 for a bare channel") USUAL(0.0F, 1.0F);
    float air PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance over which the air lets 1/e of that light through") USUAL(0.1F, 100.0F);
    float brightening PARAMETER(parameter_unit_stop, -24.0F, 24.0F, "Stops of light the whole picture gains at the peak") USUAL(0.0F, 2.0F);
    float seconds MEANING("Time since the leader set out");
    float shutter PARAMETER(parameter_unit_second, 0.0F, 60.0F, "Time the picture is exposed for from then on, over which strokes are averaged. 0 for an instant") USUAL(0.0F, 0.05F);
    shading_camera_view view MEANING("Camera that sees it, and how the depth of the scene is stored");
    shading_color_encoding source MEANING("How the picture is stored");
    shading_color_encoding destination MEANING("How the result is stored");
} effect_lightning;

typedef enum __attribute__((enum_extensibility(closed))) effect_lightning_role : uint32_t {
    effect_lightning_role_scene MEANING("Picture behind the bolt, none for its light alone"),
    effect_lightning_role_depth MEANING("Depth of the scene, which hides what lies behind it"),
    effect_lightning_role_picture MEANING("The bolt over that picture")
} effect_lightning_role;

#endif

// --- [PRESETS]

PRESET effect_lightning_channel effect_lightning_channel_cloud_to_ground = {
    .width = 0.3F,
    .unevenness = 0.22F,
    .taper = 0.48F,
    .forks = 16U,
    .chance = 0.68F,
    .fork_length = 0.46F,
    .spread = 0.7F,
    .speed = 2.0e+5F,
    .bends = {.displacement = 0.09F, .roughness = 0.5F, .depth = 6U}
};

PRESET effect_lightning_channel effect_lightning_channel_arc = {
    .width = 0.004F, .unevenness = 0.1F, .taper = 0.4F, .forks = 3U, .chance = 0.5F, .fork_length = 0.15F, .spread = 0.7F, .bends = {.displacement = 0.12F, .roughness = 0.5F, .depth = 5U}
};

PRESET effect_lightning_flash effect_lightning_flash_storm = {
    .strokes = 4U, .pause = 0.057F, .variety = 0.5F, .decay = 0.02F, .repeat = 0.7F, .afterglow = 0.12F, .cooling = 0.15F, .leader = 0.02F, .forks = 0.6F
};

PRESET effect_lightning_gas effect_lightning_gas_air = {.core = {0.61F, 0.695F, 1.0F}, .halo = {0.1F, 0.24F, 1.0F}, .cooling = {1.0F, 0.659F, 0.379F}};

PRESET effect_lightning_gas effect_lightning_gas_neon = {.core = {1.0F, 0.42F, 0.2F}, .halo = {1.0F, 0.09F, 0.015F}, .cooling = {0.6F, 0.04F, 0.005F}};

PRESET effect_lightning_gas effect_lightning_gas_argon = {.core = {0.72F, 0.55F, 1.0F}, .halo = {0.4F, 0.14F, 1.0F}, .cooling = {0.3F, 0.05F, 0.6F}};

PRESET effect_lightning_gas effect_lightning_gas_krypton = {.core = {0.9F, 0.93F, 1.0F}, .halo = {0.6F, 0.68F, 1.0F}, .cooling = {0.36F, 0.5F, 0.42F}};

PRESET effect_lightning_gas effect_lightning_gas_xenon = {.core = {0.74F, 0.9F, 1.0F}, .halo = {0.3F, 0.55F, 1.0F}, .cooling = {0.2F, 0.3F, 0.5F}};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

[[gnu::nothrow]] MEANING("Grows a bolt along a way. Gives the rows it takes, and writes them where capacity holds that many") size_t effect_lightning_grow(
    const effect_lightning_channel* _Nonnull channel, const field_branch_station* _Nullable way, size_t way_count, field_branch_station* _Nullable grown, size_t capacity);

[[gnu::nothrow]]
MEANING("Writes all a shader needs to draw the bolt in one block, an effect_lightning_drawing with its tree and rows behind it. Gives the bytes it takes, 0 for a bolt without a way") size_t
effect_lightning_write(const effect_lightning* _Nonnull lightning, void* _Nullable block, size_t size);

[[gnu::nothrow]] MEANING("Tubes that light a scene as the bolt does now, in as few or many as fit: the channel in even lengths, then its largest forks. Gives how many it wrote") size_t
effect_lightning_lamps_read(const effect_lightning* _Nonnull lightning, metal_light* _Nullable lamps, size_t capacity);

[[gnu::nothrow]] size_t effect_lightning_plan(
    const effect_lightning* _Nonnull lightning, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

struct Lightning {
    struct Passing {
        float gap;
        float away;
        float radius;
        float pixel;
        float behind;
        float ahead;
    };

    struct Passings {
        metal::array<Passing, 2> nearest;
        float2 covered;
    };

    effect_lightning_drawing drawing;
    const device uchar* grown;

    static auto of(const device uchar* const block) -> Lightning { return {*reinterpret_cast<const device effect_lightning_drawing*>(block), block + sizeof(effect_lightning_drawing)}; }

    auto shining(const uint kind, const float radius) const -> float { return kind > 0U ? metal::sqrt(metal::saturate(radius / drawing.widest)) : 1.0F; }

    auto passed(const Ray ray, const Ray beside, const float farthest) const -> Passings {
        const Path_tree tree{reinterpret_cast<const device field_tree*>(grown)};
        const auto stations = reinterpret_cast<const device field_branch_station*>(grown + drawing.tree_bytes);
        const float front = drawing.front;
        const float3 shift = beside.origin - ray.origin;
        const float3 widening = beside.direction - ray.direction;
        const float2 pixel(metal::length(shift), metal::length(widening));
        const auto flattened = [&](const float3 held) { return held - metal::dot(held, ray.direction) * ray.direction; };
        const auto bound = [&](const device field_tree_node& node) {
            const auto middle = [&](const uint axis) { return 0.5F * (float4(node.low[axis]) + float4(node.high[axis])) - ray.origin[axis]; };
            const auto half_side = [&](const uint axis) { return 0.5F * (float4(node.high[axis]) - float4(node.low[axis])); };
            const auto length_of = [](const float4 x, const float4 y, const float4 z) { return metal::sqrt(x * x + y * y + z * z); };
            const float4 x = middle(0U);
            const float4 y = middle(1U);
            const float4 z = middle(2U);
            const float3 way = ray.direction;
            const float4 around = length_of(half_side(0U), half_side(1U), half_side(2U));
            const float4 farther = metal::max(x * way.x + y * way.y + z * way.z + around, 0.0F);
            const float4 gap = length_of(y * way.z - z * way.y, z * way.x - x * way.z, x * way.y - y * way.x) - around - float4(node.width) - 0.75F * (pixel.x + farther * pixel.y);
            return metal::select(gap, float4(INFINITY), farther <= 0.0F);
        };
        const auto measured = [&](const field_tree_leaf leaf, const uint, const Passings held) {
            const field_branch_station to = stations[leaf.source];
            const float before = to.parent > 0U ? stations[to.parent - 1U].arrival : to.arrival;
            const float risen = to.arrival <= front ? 1.0F : safe_div(front - before, to.arrival - before);
            const float shown = metal::saturate(safe_div(risen - leaf.shares.x, leaf.shares.y - leaf.shares.x));
            const float3 start = float3(leaf.start) - ray.origin;
            const float3 way = shown * (float3(leaf.end) - float3(leaf.start));
            const float3 across = flattened(way);
            const float3 off = flattened(start);
            const float squared = metal::length_squared(across);
            const float along = safe_div(-metal::dot(off, across), squared);
            const float share = metal::saturate(along);
            const float radius = metal::mix(leaf.widths.x, leaf.widths.y, shown * share);
            const float depth = metal::dot(start + share * way, ray.direction);
            const float width = metal::length(shift + depth * widening);
            const float away = metal::length(off + share * across);
            const float passing = metal::mix(leaf.start_along, leaf.end_along, shown * share);
            const Passing found{away - radius - 0.5F * width, away, radius, width, passing, tree.extents()[leaf.source].length - passing};
            const uint kind = metal::min(to.order, 1U);
            const auto met = [&] {
                const float length = metal::sqrt(squared);
                const float covered = outline_coverage(metal::length(off + along * across), 2.0F * radius, width) * outline_coverage((along - 0.5F) * length, length, width);
                Passings next = held;
                next.nearest[kind] = found.gap < held.nearest[kind].gap ? found : held.nearest[kind];
                next.covered[kind] += shining(kind, radius) * covered;
                return next;
            };
            return metal::any(way != 0.0F) && radius > 0.0F && depth > 0.0F && depth < farthest ? met() : held;
        };
        const Passing none{drawing.support, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F};
        return tree.walked(Passings{{{none, none}}, float2(0.0F)}, bound, [](const Passings held) { return metal::max3(held.nearest[0].gap, held.nearest[1].gap, 0.0F); }, measured);
    }

    auto seen(const Ray ray, const Ray beside, const float farthest = INFINITY) const -> metal::float2x3 {
        const Passings found = passed(ray, beside, farthest);
        const float support = drawing.support;
        const auto core = [&](const uint kind) {
            const Passing near = found.nearest[kind];
            const float width = 2.0F * near.radius;
            const float resolved = metal::smoothstep(0.5F, 1.0F, safe_div(width, near.pixel));
            return metal::mix(found.covered[kind], shining(kind, near.radius) * outline_coverage(near.away, width, near.pixel), resolved);
        };
        const auto halo = [&](const uint kind) {
            const Passing near = found.nearest[kind];
            const float pixel = metal::max(near.pixel, FLT_MIN);
            const float away = metal::max(near.away, FLT_MIN);
            const float2 sides = near.away + float2(-0.5F, 0.5F) * pixel;
            const float2 spread = metal::clamp(sides, -near.radius, near.radius) + metal::sign(sides) * near.radius * metal::log(metal::max(metal::abs(sides) / near.radius, 1.0F));
            const float turned = M_1_PI_F * (metal::precise::atan2(near.behind, away) + metal::precise::atan2(near.ahead, away));
            const float past = metal::max(near.away - near.radius, 0.0F);
            const float ended = 1.0F - metal::smoothstep(0.75F * support, support, past);
            return shining(kind, near.radius) * drawing.glow * turned * ended * metal::exp(-past * drawing.extinction) * (spread.y - spread.x) / pixel;
        };
        return fold(Steps<2U>(), metal::float2x3(0.0F), [&](const uint kind, const metal::float2x3 held) {
            return held + metal::float2x3(core(kind) * float3(drawing.core[kind]), (found.nearest[kind].radius > 0.0F ? halo(kind) : 0.0F) * float3(drawing.halo[kind]));
        });
    }

    auto light(const Ray ray, const Ray beside, const float farthest = INFINITY) const -> float3 { return seen(ray, beside, farthest) * float2(1.0F); }

    auto over(const float4 base, const float3 shone) const -> float4 { return lit_over(float4(base.rgb * drawing.brightening, base.a), shone); }
};

[[gnu::always_inline]] static inline auto drawn(const thread effect_lightning_drawing& record, const Site at) -> float4 {
    const Lightning bolt{record, at.payload};
    const auto through = [&](const float across) { return Ray{float3(at.position - at.bounds.xy + float2(across, 0.0F), 1.0F), float3(0.0F, 0.0F, -1.0F)}; };
    const metal::float2x3 seen = bolt.seen(through(0.0F), through(at.pixel));
    return at.shown(bolt.over(at.linear(at.center()), at.linear(at.colors[0]).rgb * seen[0] + at.linear(at.colors[1]).rgb * seen[1]));
}
#endif
