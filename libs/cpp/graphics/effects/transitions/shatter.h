#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#include "scene.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/random/hash.h"

#include "exposure.h"
#include "fronts.h"
#include "solids.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_transition_shard {
    packed_float2 outline MEANING("Corners of one convex part of it, in meters from the point it turns about")[effect_transition_limit_corners];
    packed_float2 home MEANING("Point on the pane it turns about, in meters from the middle of the frame. All parts of a shard share it, with their release, their fall and their pose");
    packed_float2 middle MEANING("Middle of this part, from that point");
    float radius MEANING("Farthest corner from the middle, 0 for no part");
    float size MEANING("Farthest the whole shard reaches from the point it turns about");
    float release MEANING("Seconds until it comes loose");
    float fall MEANING("Pull downward, in meters a second squared");
    uint32_t corners;
    uint32_t cracked MEANING("Edges that lie on a crack, a bit each");
    uint32_t body MEANING("Number the parts of one shard share");
    uint32_t bears MEANING("1 for the part that takes strikes for the shard, even where the pivot lies outside it");
} effect_transition_shard;

typedef struct effect_transition_shard_pose {
    packed_float3 position MEANING("Point it turns about, in meters from the middle of the frame");
    packed_float3 velocity MEANING("Meters a second");
    packed_float3 spin MEANING("Radians a second");
    packed_quaternion attitude;
} effect_transition_shard_pose;

typedef struct effect_transition_shard_layer {
    packed_float4 color;
    float depth;
    uint32_t index;
} effect_transition_shard_layer;

typedef struct effect_transition_label {
    uint32_t left;
    uint32_t top;
    uint32_t right;
    uint32_t bottom;
    uint32_t area;
    uint32_t first;
    uint32_t x[2];
    uint32_t y[2];
} effect_transition_label;

typedef struct effect_transition_shard_grid {
    simd_float2 extent MEANING("Pixels the pictures fill");
    simd_float2 origin MEANING("Pixels of the output before them, from the side the change starts on");
    uint32_t pieces MEANING("Pieces the cracks or the sites are asked for, zero for labels");
    uint32_t count MEANING("Places for those that exist");
    uint32_t across MEANING("Tiles in a row of the output");
    float stand MEANING("Physical seconds at which the poses stand");
    float duration MEANING("Physical seconds of fracture and flight");
    float pace MEANING("Seconds a crack takes to travel a meter");
} effect_transition_shard_grid;

static_assert(sizeof(effect_transition_shard) == 112U && alignof(effect_transition_shard) == 4U);
static_assert(sizeof(effect_transition_shard_pose) == 52U && alignof(effect_transition_shard_pose) == 4U);
static_assert(sizeof(effect_transition_shard_layer) == 24U && alignof(effect_transition_shard_layer) == 4U);
static_assert(sizeof(effect_transition_label) == 40U && alignof(effect_transition_label) == 4U);
static_assert(sizeof(effect_transition_shard_grid) == 40U && alignof(effect_transition_shard_grid) == 8U);

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Shutter_sample {
    float share;
    float time;
};

struct Shard_instance {
    const device effect_transition_shard* shard;
    effect_transition_shard_pose pose;
    float thickness;
    float loose;
    float half_time;
    float still;

    static auto at(const device effect_transition_shard* const shards,
        const device effect_transition_shard_pose* const poses,
        const uint index,
        const effect_transition_scene& scene,
        const effect_transition_shard_grid grid,
        const float2 moments) -> Shard_instance;

    auto after(const float time) const -> Shard_instance;

    auto laid(const float3 point) const -> float3 { return graphics::shading::inverse_rotated(float4(pose.attitude), point); }

    auto turned(const float3 vector) const -> float3 { return rotated(float4(pose.attitude), vector); }

    MEANING("Way out of the pane across one side, how far that side lies along it, and 1 where it is a crack") auto edge(const uint side) const -> float4 {
        const float2 from = shard->outline[side];
        const float2 along = safe_normalize(float2(shard->outline[side + 1U < shard->corners ? side + 1U : 0U]) - from);
        return float4(along.y, -along.x, wedge(from, along), float(shard->cracked >> side & 1U));
    }

    auto bounds() const -> Solid_bounds {
        const float2 middle(shard->middle);
        const float3 velocity(pose.velocity);
        const float sweep =
            half_time * (metal::length(float3(velocity.xz, metal::abs(velocity.y) + 0.5F * metal::abs(shard->fall) * half_time)) + metal::length(float3(pose.spin)) * metal::length(middle));
        return {float3(pose.position) + turned(float3(middle, 0.0F)), metal::length(float2(shard->radius, thickness)) + sweep, sweep};
    }

    auto breadth(const float3 direction) const -> float { return thickness + 2.0F * shard->radius * metal::abs(laid(direction).z); }

    auto cut(const Ray ray) const -> Solid_hit {
        const Ray inside{laid(ray.origin - float3(pose.position)), laid(ray.direction)};
        const Solid_hit slab = Solid_hit{}.between(inside, float3(0.0F, 0.0F, 1.0F), float2(0.0F, thickness), uint2(0U, 1U));
        const Solid_hit hit = fold(Steps<effect_transition_limit_corners>(shard->corners), slab, [&](const uint side, const Solid_hit held) {
            const float4 rim = edge(side);
            return held.cut(inside, float3(rim.xy, 0.0F), rim.z, 2U + side);
        });
        return with<&Solid_hit::normal>(hit, turned(hit.normal));
    }

    auto silhouette(const Ray eye) const -> float2 {
        const float3 origin = laid(eye.origin - float3(pose.position));
        const float3 drift = -laid(float3(pose.velocity));
        const float3 direction = laid(eye.direction);
        const float height = metal::abs(direction.z);
        const float2 slope = metal::copysign(1.0F, direction.z) * direction.xy;
        const float2 lateral(-direction.y, direction.x);
        const float2 start = origin.xy * height - origin.z * slope;
        const float2 travel = drift.xy * height - drift.z * slope;
        const float3 gravity = laid(float3(0.0F, 0.5F * shard->fall * half_time * half_time, 0.0F));
        const float3 spin(pose.spin);
        const float3 axis = laid(safe_normalize(spin));
        const float chord = 2.0F * metal::length(float2(metal::length(float2(shard->middle)) + shard->radius, thickness)) * metal::sin(0.5F * metal::min(metal::length(spin) * half_time, M_PI_F));
        const auto sweep = [&](const float3 normal) { return metal::max(0.0F, metal::dot(normal, gravity)) + chord * metal::length(metal::cross(axis, normal)); };
        const auto clipped = [](const float2 window, const float gap, const float rate) {
            return rate < 0.0F   ? float2(metal::max(window.x, gap / rate), window.y)
                   : rate > 0.0F ? float2(window.x, metal::min(window.y, gap / rate))
                   : gap < 0.0F  ? float2(INFINITY, -INFINITY)
                                 : window;
        };
        const auto projected = [&](const uint side, const float4 held) {
            const float4 rim = edge(side);
            const float depth = metal::dot(rim.xy, slope);
            const float reach = rim.z * height + thickness * metal::max(depth, 0.0F) + sweep(float3(rim.xy * height, -depth));
            const float2 window = clipped(held.xy, reach - metal::dot(rim.xy, start), metal::dot(rim.xy, travel));
            const float across = metal::dot(lateral, float2(shard->outline[side]) - origin.xy);
            return float4(window, metal::max(held.zw, float2(across, -across)));
        };
        const float4 span = fold(Steps<effect_transition_limit_corners>(shard->corners), float4(-half_time, half_time, -INFINITY, -INFINITY), projected);
        const float rate = metal::dot(lateral, drift.xy);
        const float3 normal(lateral, 0.0F);
        return clipped(clipped(span.xy, span.z + sweep(normal), rate), span.w + sweep(-normal), -rate);
    }

    auto crossing_span(const Ray eye, const float draw) const -> Shutter_sample {
        const auto swept = [&] {
            const float2 ends = silhouette(eye);
            const float moving = metal::max(ends.y - ends.x, 0.0F);
            const auto attached = [&] {
                const Solid_hit hit = after(-half_time).cut(eye);
                return hit.far > hit.near;
            };
            const float resting = still > 0.0F && attached() ? still : 0.0F;
            const float seen = resting + moving;
            const float sample = seen * draw;
            return Shutter_sample{seen / (still + 2.0F * half_time), sample < resting || moving == 0.0F ? -half_time : ends.x + (sample - resting)};
        };
        return half_time > 0.0F ? swept() : Shutter_sample{.share = 1.0F, .time = 0.0F};
    }

    auto source(const float3 point, const uint) const -> float2 { return float2(shard->home) + laid(point - float3(pose.position)).xy; }
};

struct Shard_pane {
    enum : uint { least_taps = effect_transition_shatter::least_taps, visits = effect_transition_shatter::visits, lanes = effect_transition_limit_lanes };

    enum : uint { most_words = effect_transition_limit_shards / effect_transition_limit_lanes };

    struct Shown {
        float4 color = float4(0.0F);
        float depth = INFINITY;
    };

    struct Laid {
        float shade = 0.0F;
        float opaque MEANING("Nearest shard that hides all behind it") = INFINITY;
    };

    struct Stack {
        float4 color = float4(0.0F);
        uint body MEANING("Shard whose parts were laid last") = 0U;
        float before MEANING("What lay there ahead of that shard, as its parts add up and never cover each other") = 0.0F;
        bool more = true;
    };

    const effect_transition_scene& scene;
    const effect_transition_shatter& settings;
    effect_transition_shard_grid grid;
    const device effect_transition_shard* shards;
    const device effect_transition_shard_pose* poses;
    const device uint* tiles;
    threadgroup effect_transition_shard_layer* layers;
    uint lane;

    template <typename Pictures>
    [[gnu::always_inline]] auto shown(const Transition_location at, const Eye_ray sight, const Shard_instance piece, const Solid_hit hit, const Pictures& pictures) const -> float4;

    template <typename Pictures>
    auto laid(const Transition_location at, const uint slot, const Laid prior, const Pictures& pictures) const -> Laid;

    template <typename Pictures>
    auto drawn(const Transition_location at, const Pictures& pictures) const -> float4;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTION]

static inline auto quaternion_about(const float3 turn) -> float4 {
    const float angle = metal::length(turn);
    return float4(turn * safe_div(metal::sin(0.5F * angle), angle, 0.5F), metal::cos(0.5F * angle));
}

static inline auto flown(const effect_transition_shard_pose pose, const float fall, const float time) -> effect_transition_shard_pose {
    const float3 pull(0.0F, fall * time, 0.0F);
    const float4 turned = graphics::shading::quaternion_product(quaternion_about(time * float3(pose.spin)), float4(pose.attitude));
    return {packed_float3(float3(pose.position) + time * (float3(pose.velocity) + 0.5F * pull)), packed_float3(float3(pose.velocity) + pull), pose.spin, packed_quaternion(metal::normalize(turned))};
}

static inline auto pane_thickness(const effect_transition_scene& scene) -> float {
    constexpr float thinnest = 0x1p-10F;
    return metal::max(scene.stock.thickness, thinnest * short_side(scene));
}

static inline auto pane_wall(const effect_transition_scene& scene, const effect_transition_shatter& settings) -> float { return -settings.depth - pane_thickness(scene); }

inline auto Shard_instance::at(const device effect_transition_shard* const shards,
    const device effect_transition_shard_pose* const poses,
    const uint index,
    const effect_transition_scene& scene,
    const effect_transition_shard_grid grid,
    const float2 moments) -> Shard_instance {
    const device effect_transition_shard* const shard = shards + index;
    const float loose = scene.timing.progress * grid.duration - shard->release;
    const float2 flights = metal::max(loose + moments, 0.0F) - metal::max(grid.stand - shard->release, 0.0F);
    const float duration = flights.y - flights.x;
    return {
        .shard = shard,
        .pose = flown(poses[index], shard->fall, 0.5F * (flights.x + flights.y)),
        .thickness = pane_thickness(scene),
        .loose = duration > 0.0F ? metal::max(loose + moments.x, 0.0F) + 0.5F * duration : loose + 0.5F * (moments.x + moments.y),
        .half_time = 0.5F * duration,
        .still = metal::max(moments.y - moments.x - duration, 0.0F)
    };
}

inline auto Shard_instance::after(const float time) const -> Shard_instance {
    return with<&Shard_instance::pose, &Shard_instance::loose, &Shard_instance::half_time, &Shard_instance::still>(*this, flown(pose, shard->fall, time), loose + time, 0.0F, 0.0F);
}

// --- [VISIBILITY]

template <typename Pictures>
[[gnu::always_inline]] inline auto Shard_pane::shown(const Transition_location at, const Eye_ray sight, const Shard_instance piece, const Solid_hit hit, const Pictures& pictures) const -> float4 {
    const effect_transition_stock& stock = scene.stock;
    const Traced<Shard_instance> found{piece, hit, sight.at(-hit.near)};
    const device effect_transition_shard& shard = *piece.shard;
    const bool faced = hit.face < 2U;
    const float2 origin(settings.cracks.center);
    const float2 pane = piece.source(found.point, hit.face);
    const float opening = piece.loose > 0.0F ? 1.0F : ramp(at.progress * grid.duration - grid.pace * metal::distance(pane, origin), grid.pace * at.step().y);
    const float3 rim = fold(Steps<effect_transition_limit_corners>(shard.corners), float3(0.0F, 0.0F, INFINITY), [&](const uint side, const float3 held) {
        const float4 edge = piece.edge(side);
        const float inside = edge.z - metal::dot(edge.xy, pane - float2(shard.home));
        return inside < held.z && edge.w > 0.0F ? float3(edge.xy, inside) : held;
    });
    const auto chipped_width = [&] {
        const float scale = metal::max(stock.fiber, at.step().y);
        const float noise = fbm(pane / scale, {.detail = 0.0F, .roughness = 0.5F, .lacunarity = 2.0F}, scene.frame.seed, at.step().y / scale);
        return metal::max(stock.bevel + stock.raggedness * metal::clamp(noise, -1.0F, 1.0F), 0.0F);
    };
    const float width = stock.raggedness > 0.0F && rim.z < stock.bevel + stock.raggedness ? chipped_width() : stock.bevel;
    const float chipped = opening * ramp(width - rim.z, width) * float(width > 0.0F && faced);
    const float2 lean = 2.0F * settings.settle * opening * (unit_draws(shard.body, 1U).xy - 0.5F);
    const float3 surface = faced ? metal::normalize(hit.normal + piece.turned(float3(rim.xy * chipped + lean, 0.0F))) : hit.normal;
    const auto refracted = [&] {
        constexpr float edge_on = 0.2F;
        const float2 bend = (stock.ior - 1.0F) * (surface.xy - hit.normal.xy) * (found.point.z - pane_wall(scene, settings));
        const float2 slab = piece.thickness * (1.0F - 1.0F / stock.ior) * hit.normal.xy;
        const float4 beyond = pictures.second(at.frame_uv(sight.at(pane_wall(scene, settings)).xy - bend - slab));
        return beyond.rgb * metal::powr(metal::max(stock.edge.rgb, FLT_EPSILON), 1.0F / metal::max(metal::abs(hit.normal.z), edge_on));
    };
    const float through = faced ? stock.clarity * opening : 0.0F;
    const float whitened = faced ? stock.edge.a * chipped * metal::saturate(width / at.step().y) : 1.0F;
    const float3 clear = through > 0.0F ? through * refracted() : float3(0.0F);
    const Sheet_view seen{
        .normal = surface,
        .ways = metal::float2x3(piece.turned(float3(1.0F, 0.0F, 0.0F)), piece.turned(float3(0.0F, 1.0F, 0.0F))),
        .toward = sight.toward(),
        .coat = float4(metal::mix(clear, stock.edge.rgb, whitened), 1.0F - (1.0F - through) * (1.0F - whitened)),
        .reverse = hit.face == 1U
    };
    const Sheet_layer sheet = printed(at, sight, found, [&](const float2 uv, const metal::float2x2 steps) { return sheet_layer(scene, at, uv, steps, seen, pictures); });
    return float4(sheet.color.rgb, 1.0F - sheet.passing.a);
}

template <typename Pictures>
inline auto Shard_pane::laid(const Transition_location at, const uint slot, const Laid prior, const Pictures& pictures) const -> Laid {
    const float wall = pane_wall(scene, settings);
    const Eye_ray sight = Eye_ray::through(scene, at);
    const Ray falling{float3(sight.point, 0.0F), -sight.rising()};
    const float2 moments = (at.exposed() - scene.timing.progress) * grid.duration;
    const Shard_instance piece = Shard_instance::at(shards, poses, layers[slot].index, scene, grid, moments);
    const auto crossed = [&]() -> Shown {
        const Shutter_sample span = piece.crossing_span(falling, at.lens.x);
        const auto sampled = [&]() -> Shown {
            const Shard_instance sample = span.time != 0.0F ? piece.after(span.time) : piece;
            const Solid_hit hit = sample.cut(falling);
            const bool outside = hit.face < 2U || grid.pieces != 0U || (sample.shard->cracked >> (hit.face - 2U) & 1U) != 0U;
            const bool visible = outside && hit.far > hit.near && 1.0F + sight.perspective * hit.near > 0.0F && hit.near < metal::min(-wall, prior.opaque);
            return visible ? Shown{span.share * shown(at, sight, sample, hit, pictures), hit.near} : Shown{};
        };
        return span.share > 0.0F ? sampled() : Shown{};
    };
    const Solid_bounds bounds = piece.bounds();
    const Shown own = -bounds.center.z - bounds.radius < prior.opaque && bounds.passed(falling).margin >= 0.0F ? crossed() : Shown{};
    layers[slot].color = packed_float4(own.color);
    layers[slot].depth = own.depth;
    const float opaque = own.color.a >= 1.0F ? own.depth : prior.opaque;
    const auto cast = [&] {
        const float footprint = at.step().y * (1.0F - sight.perspective * wall);
        return shaded([&](const float none, const auto step) { return step(piece, none); }, Lamp::leaving(scene, at.progress), sight.at(wall), footprint);
    };
    return {scene.light.shadow > 0.0F && opaque == INFINITY ? metal::max(prior.shade, cast()) : prior.shade, opaque};
}

template <typename Pictures>
inline auto Shard_pane::drawn(const Transition_location at, const Pictures& pictures) const -> float4 {
    const uint words = (grid.count + lanes - 1U) / lanes;
    const uint2 tile = uint2(metal::floor(at.uv * at.extent + grid.origin)) / uint(effect_transition_limit_tile);
    const uint mask = lane < words ? tiles[(tile.y * grid.across + tile.x) * words + lane] : 0U;
    const auto [first, count] = simd_ranked(metal::popcount(mask));
    fold(Steps<lanes>(metal::popcount(mask)), mask, [&, first = first](const uint offset, const uint rest) {
        layers[first + offset].index = lane * lanes + metal::ctz(rest);
        return rest & (rest - 1U);
    });
    metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
    const Steps<most_words> rounds((count + lanes - 1U) / lanes);
    const Laid seen = fold(rounds, Laid{}, [&, count = count](const uint round, const Laid held) {
        const uint slot = round * lanes + lane;
        const Laid own = slot < count ? laid(at, slot, held, pictures) : held;
        return Laid{own.shade, metal::simd_min(own.opaque)};
    });
    const auto nearer = [&, count = count](const uint, const Stack held) {
        const uint own = fold(rounds, lane, [&](const uint round, const uint best) {
            const uint slot = round * lanes + lane;
            return slot < count && layers[slot].depth < layers[best].depth ? slot : best;
        });
        const float depth = own < count ? layers[own].depth : INFINITY;
        const float nearest = metal::simd_min(depth);
        const uint slot = metal::simd_min(depth == nearest ? own : UINT_MAX);
        const auto over = [&] {
            const float4 color = metal::simd_shuffle(own == slot ? float4(layers[own].color) : float4(0.0F), ushort(slot % lanes));
            own == slot ? void(layers[own].depth = INFINITY) : void();
            const uint body = shards[layers[slot].index].body;
            const float before = body == held.body ? held.before : held.color.a;
            return Stack{held.color + metal::min(1.0F - before, safe_div(1.0F - held.color.a, color.a, 1.0F)) * color, body, before};
        };
        return nearest < INFINITY ? over() : with<&Stack::more>(held, false);
    };
    const Stack stack = fold(Steps<effect_transition_limit_shards>(count), Stack{}, nearer, [](const Stack held) { return held.more && held.color.a < 1.0F; });
    const float2 behind = Eye_ray::through(scene, at).at(pane_wall(scene, settings)).xy;
    const float4 background = metal::simd_broadcast_first(metal::simd_is_first() ? pictures.second(at.frame_uv(behind)) : float4(0.0F));
    return source_over(bared(scene, at, background, metal::simd_max(seen.shade)), stack.color);
}

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene&, const Shard_pane& pane, const Transition_location at, const Pictures pictures) -> float4 {
    return pane.drawn(at, pictures);
}

#endif
