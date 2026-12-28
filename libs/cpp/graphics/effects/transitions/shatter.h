#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "scene.h"
#ifdef __METAL_VERSION__
#include "exposure.h"
#include "fronts.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/random/hash.h"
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
    float fall MEANING("Pull downward that brings it out of the frame in time, in meters a second squared");
    uint32_t corners;
    uint32_t cracked MEANING("Edges that lie on a crack, a bit each");
    uint32_t body MEANING("Number the parts of one shard share");
    uint32_t bears MEANING("1 for the part that holds the point it turns about, which stands for the shard as others strike it");
} effect_transition_shard;

typedef struct effect_transition_shard_pose {
    packed_float3 position MEANING("Point it turns about, in meters from the middle of the frame");
    packed_float3 velocity MEANING("Meters a second");
    packed_float3 spin MEANING("Radians a second");
    metal_packed_quaternion attitude;
} effect_transition_shard_pose;

typedef struct effect_transition_shard_geometry {
    simd_float4 sphere;
    simd_float4 edges[effect_transition_limit_corners];
    float sweep;
    uint32_t reserved[3];
} effect_transition_shard_geometry;

typedef struct effect_transition_shard_layer {
    packed_float4 color;
    float depth;
    uint32_t next;
    uint32_t index;
} effect_transition_shard_layer;

typedef struct effect_transition_shard_grid {
    simd_float2 extent MEANING("Pixels the pictures fill");
    simd_float2 origin MEANING("Pixels of the output before them, from the side the change starts on");
    uint32_t pieces MEANING("Pieces the cracks are asked for");
    uint32_t count MEANING("Places for those that exist");
    uint32_t across MEANING("Tiles in a row of the output");
    float stand MEANING("Seconds into the transition at which the poses stand");
} effect_transition_shard_grid;

static_assert(sizeof(effect_transition_shard) == 112U && alignof(effect_transition_shard) == 4U);
static_assert(sizeof(effect_transition_shard_pose) == 52U && alignof(effect_transition_shard_pose) == 4U);
static_assert(sizeof(effect_transition_shard_geometry) == 160U && alignof(effect_transition_shard_geometry) == 16U);
static_assert(sizeof(effect_transition_shard_layer) == 28U && alignof(effect_transition_shard_layer) == 4U);
static_assert(sizeof(effect_transition_shard_grid) == 32U && alignof(effect_transition_shard_grid) == 8U);

#ifdef __METAL_VERSION__

// --- [GEOMETRY]

struct Shard_edge {
    float2 outward;
    float distance;

    static auto of(const effect_transition_shard& shard, const uint index) -> Shard_edge {
        const float2 from = shard.outline[index];
        const float2 to = shard.outline[index + 1U < shard.corners ? index + 1U : 0U];
        const float2 along = safe_normalize(to - from);
        const float2 outward(along.y, -along.x);
        return {outward, metal::dot(outward, from)};
    }
};

struct Shard_tile_masks {
    enum : uint { bits = metal::numeric_limits<uint>::digits, most_words = (effect_transition_limit_shards + bits - 1U) / bits };

    uint words;
    uint across;
    bool shadows;

    static auto of(const effect_transition_scene& scene, const effect_transition_shard_grid grid) -> Shard_tile_masks {
        return {(grid.count + bits - 1U) / bits, grid.across, scene.light.shadow > 0.0F};
    }

    auto start(const uint2 tile) const -> uint { return (1U + uint(shadows)) * words * (tile.y * across + tile.x); }

    auto pieces(const device uint* const list, const uint word) const -> uint2 { return uint2(list[word], shadows ? list[words + word] : 0U); }
};

// --- [MOTION]

static inline auto quaternion_about(const float3 turn) -> float4 {
    const float angle = metal::length(turn);
    return float4(turn * safe_div(metal::sin(0.5F * angle), angle, 0.5F), metal::cos(0.5F * angle));
}

static inline auto flown(const effect_transition_shard_pose pose, const float fall, const float time) -> effect_transition_shard_pose {
    const float3 pull(0.0F, fall * time, 0.0F);
    const float4 turned = shading::quaternion_product(quaternion_about(time * float3(pose.spin)), float4(pose.attitude));
    return {
        packed_float3(float3(pose.position) + time * (float3(pose.velocity) + 0.5F * pull)), packed_float3(float3(pose.velocity) + pull), pose.spin, metal_packed_quaternion(metal::normalize(turned))
    };
}

static inline auto pane_thickness(const effect_transition_scene& scene) -> float {
    constexpr float thinnest = 0x1p-10F;
    return metal::max(scene.stock.thickness, thinnest * short_side(scene));
}

static inline auto pane_wall(const effect_transition_scene& scene, const effect_transition_shatter& settings) -> float { return -settings.depth - pane_thickness(scene); }

struct Shard_window {
    float4 edges;
    float4 slants;
    float perspective;
    Lamp lamp;
    float3 receiver;
    float spread;
    float footprint;

    static auto of(const effect_transition_scene& scene, const effect_transition_shatter& settings, const float2 extent, const float2 first, const float2 last) -> Shard_window {
        const float side = short_side(scene);
        const float unit = side / metal::min(extent.x, extent.y);
        const float perspective = scene.camera.perspective / side;
        const float4 edges = float4(0.5F * extent - first, last - 0.5F * extent) * unit;
        const float4 slopes = perspective * edges;
        const float wall = pane_wall(scene, settings);
        const float scale = 1.0F - perspective * wall;
        const float2 middle = 0.5F * (edges.zw - edges.xy);
        const float spread = 0.5F * metal::length(edges.xy + edges.zw);
        return {edges, metal::sqrt(1.0F + slopes * slopes), perspective, Lamp::of(scene.light), float3(middle * scale, wall), spread * scale, scale * unit};
    }

    auto rays(const device effect_transition_shard_geometry& piece, const bool2 wanted) const -> uint2 {
        const float3 center = piece.sphere.xyz;
        const float radius = piece.sphere.w;
        const float scale = 1.0F - perspective * center.z;
        const float4 margins = edges * scale + float4(center.xy, -center.xy);
        const bool visible = wanted.x && center.z + radius > receiver.z && scale + perspective * radius > 0.0F && metal::all(margins >= -slants * radius);
        const auto shadowed = [&] {
            const Bounds_pass pass = Solid_bounds{center, radius, piece.sweep}.passed({receiver, lamp.direction});
            return pass.along + radius + spread > 0.0F && lamp.reached(pass, footprint) >= -spread * (1.0F + lamp.radius);
        };
        return uint2(visible, wanted.y && shadowed());
    }
};

struct Shutter_sample {
    float share;
    float time;
};

struct Shard_instance {
    const device effect_transition_shard* shard;
    const device effect_transition_shard_geometry* geometry;
    float3 position;
    float4 attitude;
    float3 velocity;
    float3 spin;
    float thickness;
    float loose;
    float half_time;
    float still;

    static auto at(const device effect_transition_shard* const shards,
        const device effect_transition_shard_pose* const poses,
        const uint index,
        const effect_transition_scene& scene,
        const float stand,
        const float2 moments,
        const device effect_transition_shard_geometry* const geometry = nullptr) -> Shard_instance {
        const device effect_transition_shard* const shard = shards + index;
        const float loose = scene.timing.progress * scene.timing.seconds - shard->release;
        const float2 flights = metal::max(loose + moments, 0.0F) - metal::max(stand - shard->release, 0.0F);
        const float duration = flights.y - flights.x;
        const effect_transition_shard_pose pose = flown(poses[index], shard->fall, 0.5F * (flights.x + flights.y));
        return {
            .shard = shard,
            .geometry = geometry,
            .position = float3(pose.position),
            .attitude = float4(pose.attitude),
            .velocity = float3(pose.velocity),
            .spin = float3(pose.spin),
            .thickness = pane_thickness(scene),
            .loose = duration > 0.0F ? metal::max(loose + moments.x, 0.0F) + 0.5F * duration : loose + 0.5F * (moments.x + moments.y),
            .half_time = 0.5F * duration,
            .still = metal::max(moments.y - moments.x - duration, 0.0F)
        };
    }

    auto after(const float time) const -> Shard_instance {
        const float3 pull(0.0F, shard->fall * time, 0.0F);
        return {
            shard,
            geometry,
            position + (velocity + 0.5F * pull) * time,
            shading::quaternion_product(quaternion_about(spin * time), attitude),
            velocity + pull,
            spin,
            thickness,
            loose + time,
            0.0F,
            0.0F
        };
    }

    auto bounds() const -> Solid_bounds {
        const float2 middle(shard->middle);
        const float sweep = half_time * (metal::length(float3(velocity.xz, metal::abs(velocity.y) + 0.5F * metal::abs(shard->fall) * half_time)) + metal::length(spin) * metal::length(middle));
        return {position + rotated(attitude, float3(middle, 0.0F)), metal::length(float2(shard->radius, thickness)) + sweep, sweep};
    }

    auto breadth(const float3 direction) const -> float { return thickness + 2.0F * shard->radius * metal::abs(shading::inverse_rotated(attitude, direction).z); }

    auto cut(const Ray ray) const -> Solid_hit {
        const Ray inside{shading::inverse_rotated(attitude, ray.origin - position), shading::inverse_rotated(attitude, ray.direction)};
        const Solid_hit slab = Solid_hit{}.between(inside, float3(0.0F, 0.0F, 1.0F), float2(0.0F, thickness), uint2(0U, 1U));
        const Solid_hit hit = fold(Steps<effect_transition_limit_corners>(shard->corners), slab, [&](const uint side, const Solid_hit held) {
            const float3 edge = geometry->edges[side].xyz;
            return held.cut(inside, float3(edge.xy, 0.0F), edge.z, 2U);
        });
        return {rotated(attitude, hit.normal), hit.near, hit.far, hit.slant, hit.face};
    }

    auto silhouette(const Ray eye) const -> float2 {
        const float3 origin = shading::inverse_rotated(attitude, eye.origin - position);
        const float3 drift = -shading::inverse_rotated(attitude, velocity);
        const float3 direction = shading::inverse_rotated(attitude, eye.direction);
        const float height = metal::abs(direction.z);
        const float2 slope = metal::copysign(1.0F, direction.z) * direction.xy;
        const float2 lateral(-direction.y, direction.x);
        const float2 start = origin.xy * height - origin.z * slope;
        const float2 travel = drift.xy * height - drift.z * slope;
        const float3 gravity = shading::inverse_rotated(attitude, float3(0.0F, 0.5F * shard->fall * half_time * half_time, 0.0F));
        const float3 axis = shading::inverse_rotated(attitude, safe_normalize(spin));
        const float chord = 2.0F * metal::length(float2(metal::length(float2(shard->middle)) + shard->radius, thickness)) * metal::sin(0.5F * metal::min(metal::length(spin) * half_time, M_PI_F));
        const auto sweep = [&](const float3 normal) { return metal::max(0.0F, metal::dot(normal, gravity)) + chord * metal::length(metal::cross(axis, normal)); };
        const auto clipped = [](const float2 window, const float gap, const float rate) {
            return rate < 0.0F   ? float2(metal::max(window.x, gap / rate), window.y)
                   : rate > 0.0F ? float2(window.x, metal::min(window.y, gap / rate))
                   : gap < 0.0F  ? float2(INFINITY, -INFINITY)
                                 : window;
        };
        const auto projected = [&](const uint side, const float4 held) {
            const float3 edge = geometry->edges[side].xyz;
            const float depth = metal::dot(edge.xy, slope);
            const float reach = edge.z * height + thickness * metal::max(depth, 0.0F) + sweep(float3(edge.xy * height, -depth));
            const float2 window = clipped(held.xy, reach - metal::dot(edge.xy, start), metal::dot(edge.xy, travel));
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

    auto source(const float3 point, const uint) const -> float2 { return float2(shard->home) + shading::inverse_rotated(attitude, point - position).xy; }
};

// --- [VISIBILITY]

struct Shard_composite {
    uint front = UINT_MAX;
    float shade = 0.0F;
    float4 color = float4(0.0F);
    float opaque = INFINITY;
    uint body MEANING("Shard whose parts were laid last") = 0U;
    float before MEANING("What lay there ahead of that shard, as its parts add up and never cover each other") = 0.0F;
};

struct Shatter_transition {
    enum : uint { least_taps = effect_transition_shatter::least_taps, visits = effect_transition_shatter::visits, slabs = 2U };

    const effect_transition_scene& scene;
    const effect_transition_shatter& settings;
    effect_transition_shard_grid grid;
    const device effect_transition_shard* shards;
    const device effect_transition_shard_pose* poses;
    const device uint* tiles;
    const device effect_transition_shard_geometry* geometry;
    threadgroup effect_transition_shard_layer* layers;
    uint lane;

    auto insert(const uint slot, const Shard_composite prior, const float depth, const float4 color) const -> Shard_composite {
        const auto nearer = [&](const uint2 link) { return link.y != UINT_MAX && layers[link.y].depth <= depth; };
        const auto next = [&](const uint, const uint2 link) { return uint2(link.y, layers[link.y].next); };
        const uint2 link = fold(Steps<Shard_tile_masks::most_words>(), uint2(UINT_MAX, prior.front), next, nearer);
        layers[slot].color = packed_float4(color);
        layers[slot].depth = depth;
        layers[slot].next = link.y;
        link.x != UINT_MAX ? void(layers[link.x].next = slot) : void();
        return with<&Shard_composite::front, &Shard_composite::opaque>(prior, link.x == UINT_MAX ? slot : prior.front, color.a >= 1.0F ? depth : prior.opaque);
    }

    auto merged(const Shard_composite start) const -> Shard_composite {
        const auto available = [](const Shard_composite held) { return held.color.a < 1.0F && metal::simd_any(held.front != UINT_MAX); };
        return fold(
            Steps<Shard_tile_masks::bits>(),
            start,
            [&](const uint, const Shard_composite held) {
                const float depth = held.front != UINT_MAX ? layers[held.front].depth : INFINITY;
                const float nearest = metal::simd_min(depth);
                const uint slot = metal::simd_min(depth == nearest ? held.front : UINT_MAX);
                const bool taken = held.front == slot;
                const float4 color = metal::simd_shuffle(taken ? float4(layers[slot].color) : float4(0.0F), ushort(slot % Shard_tile_masks::bits));
                const uint body = shards[layers[slot].index].body;
                const float before = body == held.body ? held.before : held.color.a;
                const float share = metal::min(1.0F - before, safe_div(1.0F - held.color.a, color.a, 1.0F));
                return Shard_composite{taken ? layers[slot].next : held.front, held.shade, held.color + share * color, INFINITY, body, before};
            },
            available);
    }

    template <typename Pictures>
    [[gnu::always_inline]] auto traced(
        const Transition_location at, const uint slot, const uint count, const uint2 pieces, const Shard_composite prior, const float opacity, const Pictures& pictures) const -> Shard_composite {
        const effect_transition_light& light = scene.light;
        const effect_transition_stock& stock = scene.stock;
        const float duration = scene.timing.seconds;
        const float seconds = at.progress * duration;
        const float wall = pane_wall(scene, settings);
        const Eye_ray sight = Eye_ray::through(scene, at);
        const Ray falling{float3(sight.point, 0.0F), -sight.rising()};
        const auto shown = [&](const thread Shard_instance& piece, const thread Solid_hit& hit) {
            const Traced<Shard_instance> found{piece, hit, sight.at(-hit.near)};
            const device effect_transition_shard& shard = *piece.shard;
            const bool faced = hit.face < 2U;
            const float2 origin(settings.cracks.center);
            const float running = settings.rupture * duration / metal::length(at.half_size() + metal::abs(origin));
            const float2 pane = piece.source(found.point, hit.face);
            const float opening = piece.loose > 0.0F ? 1.0F : ramp(seconds - running * metal::distance(pane, origin), running * at.step().y);
            const float3 rim = fold(Steps<effect_transition_limit_corners>(shard.corners), float3(0.0F, 0.0F, INFINITY), [&](const uint corner, const float3 held) {
                const float4 edge = piece.geometry->edges[corner];
                const float inside = edge.z - metal::dot(edge.xy, pane - float2(shard.home));
                return inside < held.z && edge.w > 0.0F ? float3(edge.xy, inside) : held;
            });
            const float width = stock.bevel;
            const float chipped = opening * ramp(width - rim.z, width) * float(width > 0.0F && faced);
            const float2 lean = 2.0F * settings.settle * opening * (unit_draws(shard.body, 1U).xy - 0.5F);
            const float3 surface = faced ? metal::normalize(hit.normal + rotated(piece.attitude, float3(rim.xy * chipped + lean, 0.0F))) : hit.normal;
            const auto refracted = [&] {
                constexpr float edge_on = 0.2F;
                const float2 bend = (stock.ior - 1.0F) * (surface.xy - hit.normal.xy) * (found.point.z - wall);
                const float2 slab = piece.thickness * (1.0F - 1.0F / stock.ior) * hit.normal.xy;
                const float4 beyond = pictures.second(at.frame_uv(sight.point - bend - slab));
                return beyond.rgb * metal::powr(metal::max(stock.edge.rgb, FLT_EPSILON), 1.0F / metal::max(metal::abs(hit.normal.z), edge_on));
            };
            const float through = faced ? stock.clarity * opening : 0.0F;
            const float whitened = faced ? stock.edge.a * chipped * metal::saturate(width / at.step().y) : 1.0F;
            const float3 clear = through > 0.0F ? through * refracted() : float3(0.0F);
            const Sheet_view seen{
                .normal = surface,
                .ways = metal::float2x3(rotated(piece.attitude, float3(1.0F, 0.0F, 0.0F)), rotated(piece.attitude, float3(0.0F, 1.0F, 0.0F))),
                .toward = sight.toward(),
                .coat = float4(metal::mix(clear, stock.edge.rgb, whitened), 1.0F - (1.0F - through) * (1.0F - whitened)),
                .reverse = hit.face == 1U
            };
            const Sheet_layer sheet = printed(at, sight.perspective, found, [&](const float2 uv, const metal::float2x2 steps) { return sheet_layer(scene, at, uv, steps, seen, pictures); });
            return float4(sheet.color.rgb, 1.0F - sheet.passing.a);
        };
        const uint index = slot < count ? layers[slot].index : 0U;
        const uint2 masks = metal::simd_shuffle(pieces, ushort(index / Shard_tile_masks::bits));
        const auto tested = [&] {
            const uint bit = 1U << (index % Shard_tile_masks::bits);
            const float2 moments = (at.exposed() - scene.timing.progress) * duration;
            const Shard_instance piece = Shard_instance::at(shards, poses, index, scene, grid.stand, moments, geometry + index);
            const auto crossed = [&] {
                const Shutter_sample span = piece.crossing_span(falling, at.lens.x);
                const auto sampled = [&] {
                    const Shard_instance sample = span.time != 0.0F ? piece.after(span.time) : piece;
                    const Solid_hit hit = sample.cut(falling);
                    const bool visible = hit.far > hit.near && 1.0F + sight.perspective * hit.near > 0.0F && hit.near < metal::min(-wall, prior.opaque);
                    return visible ? insert(slot, prior, hit.near, opacity * span.share * shown(sample, hit)) : prior;
                };
                return span.share > 0.0F ? sampled() : prior;
            };
            const auto cast = [&] {
                const float footprint = at.step().y * (1.0F - sight.perspective * wall);
                return shaded([&](const float none, const auto step) { return step(piece, none); }, Lamp::leaving(light, at.progress), sight.at(wall), footprint);
            };
            const Solid_bounds bounds = piece.bounds();
            const bool seen = (masks.x & bit) != 0U && -bounds.center.z - bounds.radius < prior.opaque && bounds.passed(falling).margin >= 0.0F;
            const Shard_composite viewed = seen ? crossed() : prior;
            return (masks.y & bit) != 0U && viewed.opaque == INFINITY ? with<&Shard_composite::shade>(viewed, metal::max(prior.shade, cast())) : viewed;
        };
        const Shard_composite stack = slot < count && opacity > 0.0F ? tested() : prior;
        return with<&Shard_composite::opaque>(stack, metal::simd_min(stack.opaque));
    }

    template <typename Shots, typename Pictures>
    [[gnu::always_inline]] auto gathered(const Shots shots, const Pictures pictures) const -> metal::float2x4 {
        constexpr uint width = Shard_tile_masks::bits;
        const Transition_location middle = shots.at;
        const effect_transition_dissolve dissolve = scene.camera.dissolve;
        const Shard_tile_masks lists = Shard_tile_masks::of(scene, grid);
        const float2 pixel = metal::floor(middle.uv * middle.extent + grid.origin);
        const device uint* const tile = tiles + lists.start(uint2(pixel) / uint(effect_transition_limit_tile));
        const uint2 word = lane < lists.words ? lists.pieces(tile, lane) : uint2(0U);
        const Shard_window window = Shard_window::of(scene, settings, middle.extent, pixel - grid.origin, pixel + 1.0F - grid.origin);
        const uint requests = word.x | word.y;
        const uint2 pieces = fold(Steps<width>(metal::popcount(requests)), uint3(requests, 0U, 0U), [&](const uint, const uint3 held) {
            const uint bit = metal::ctz(held.x);
            const uint2 rays = window.rays(geometry[lane * width + bit], (word & (1U << bit)) != 0U);
            return uint3(held.x & (held.x - 1U), held.yz | (rays << bit));
        }).yz;
        const uint mask = pieces.x | pieces.y;
        const auto [first, count] = simd_ranked(metal::popcount(mask));
        const uint2 rays = metal::simd_sum(metal::popcount(pieces));
        fold(Steps<width>(metal::popcount(mask)), mask, [&](const uint offset, const uint rest) {
            layers[first + offset].index = lane * width + metal::ctz(rest);
            return rest & (rest - 1U);
        });
        metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
        const uint tracing = (count + width - 1U) / width;
        const uint rounds = metal::max(1U, tracing + (rays.x + width - 1U) / width);
        const uint work = visits + (scene.front_count > 0U ? 2U + uint(effect_transition_scene::visits) : 2U) * rays.x + rays.y;
        const Shots sampled = Shots::of(scene, middle, uint(effect_transition_limit_visits) / work);
        const float4 background = metal::simd_broadcast_first(metal::simd_is_first() ? pictures.second(middle.uv) : float4(0.0F));

        struct Exposure {
            Shard_composite stack;
            metal::float2x4 sum;
        };

        const auto advanced = [&](const uint turn, const Exposure prior) {
            const uint sample = turn / rounds;
            const uint round = turn % rounds;
            const Transition_location at = sampled(sample);
            const float opacity = 1.0F - left(dissolve, at.progress);
            const Shard_composite stack = round < tracing ? traced(at, round * width + lane, count, pieces, prior.stack, opacity, pictures) : merged(prior.stack);
            const auto finished = [&] {
                const float open = arrived(dissolve, at.progress, 1.0F);
                const float shade = metal::simd_max(stack.shade);
                const float4 color = source_over(dimmed(background, 1.0F - (1.0F - opacity * shade) * open), stack.color);
                return Exposure{{}, prior.sum + sampled.weighed(sample, color)};
            };
            return round + 1U == rounds ? finished() : Exposure{stack, prior.sum};
        };
        const float earliest = sampled.span().x;
        const bool clear = arrived(dissolve, earliest, 1.0F) >= 1.0F && (count == 0U || left(dissolve, earliest) >= 1.0F);
        return clear ? metal::float2x4(background, float4(1.0F)) : fold(Steps<effect_transition_limit_visits / width>(sampled.count() * rounds), Exposure{{}, metal::float2x4(0.0F)}, advanced).sum;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pictures>
[[gnu::always_inline]] static inline auto exposed(const effect_transition_scene&, const Shatter_transition& geometry, const Exposures<Shatter_transition> shots, const Pictures pictures)
    -> metal::float2x4 {
    return geometry.gathered(shots, pictures);
}

#endif
