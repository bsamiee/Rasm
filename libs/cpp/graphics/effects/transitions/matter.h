#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/image_pair.h"
#include "graphics/effects/transitions/orders.h"
#include "graphics/effects/transitions/planes.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/projections.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Shard_edge {
    float2 middle;
    float2 outward;
    float distance;

    static auto of(const shader_shard& shard, const uint index) -> Shard_edge {
        const float2 from = shard.outline[index];
        const float2 to = shard.outline[index + 1U < shard.corners ? index + 1U : 0U];
        const float2 along = metal::normalize(to - from);
        const float2 outward(along.y, -along.x);
        return {0.5F * (from + to), outward, metal::dot(outward, from)};
    }
};

struct Shard_tiles {
    enum : uint { words = shader_transition_limit_shards / 32U };

    static auto start(const uint2 tile, const float2 extent) -> uint {
        const uint across = (uint(extent.x) + shader_transition_limit_tile - 1U) / shader_transition_limit_tile;
        return 2U * words * (tile.y * across + tile.x);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROTATION]

static inline auto quaternion_about(const float3 turn) -> float4 {
    const float angle = metal::length(turn);
    return float4(turn * safe_div(metal::sin(0.5F * angle), angle, 0.5F), metal::cos(0.5F * angle));
}

static inline auto quaternion_product(const float4 a, const float4 b) -> float4 { return float4(a.w * b.xyz + b.w * a.xyz + metal::cross(a.xyz, b.xyz), a.w * b.w - metal::dot(a.xyz, b.xyz)); }

static inline auto released(const float4 turn, const float3 vector) -> float3 { return rotated(float4(-turn.xyz, turn.w), vector); }

// --- [SHARDS]

struct Placed_shard {
    const shader_shard* shard;
    uint index;
    float3 position;
    float4 attitude;
    float thickness;
    float loose;

    static auto at(const shader_shard* const shards, const shader_shard_pose* const poses, const uint index, const float thickness, const float seconds, const float moment) -> Placed_shard {
        const shader_shard_pose pose = poses[index];
        const float loose = seconds + moment - shards[index].release;
        const float moved = loose > 0.0F ? moment : 0.0F;
        const float3 position = float3(pose.position) + float3(pose.velocity) * moved;
        return {shards + index, index, position, quaternion_product(quaternion_about(float3(pose.spin) * moved), float4(pose.attitude)), thickness, loose};
    }

    auto cut(const shading::Ray_segment ray) const -> Solid_hit {
        const shading::Ray_segment inside{released(attitude, ray.origin - position), released(attitude, ray.direction)};
        const Solid_hit sheet = Solid_hit{}.cut(inside, float3(0.0F, 0.0F, 1.0F), 0.0F, 0U).cut(inside, float3(0.0F, 0.0F, -1.0F), thickness, 1U);
        const Solid_hit hit = fold(0U, metal::min(shard->corners, uint(shader_transition_limit_corners)), 1U, sheet, [&](const uint corner, const Solid_hit held) {
            const Shard_edge edge = Shard_edge::of(*shard, corner);
            return held.cut(inside, float3(edge.outward, 0.0F), edge.distance, 2U);
        });
        return {rotated(attitude, hit.normal), hit.near, hit.far, hit.slant, hit.face};
    }

    auto source(const float3 point, const uint) const -> float2 { return float2(shard->home) + released(attitude, point - position).xy; }
};

template <typename Held>
struct Bit_walk {
    uint left;
    Held held;
};

template <typename Held>
Bit_walk(uint, Held) -> Bit_walk<Held>;

struct Shattered {
    enum : uint { least_taps = 4U };

    const shader_shatter_transition& settings;
    const shader_shard* shards;
    const shader_shard_pose* poses;
    const uint* tiles;

    template <typename Pictures>
    auto operator()(const Transition_location at, const Pictures pictures) const -> float4 {
        constexpr float thinnest = 0x1p-10F;
        constexpr float eye_height = 4.0F;
        const shader_transition_light& light = settings.light;
        const float interval = settings.frame.shutter.interval;
        const float seconds = settings.frame.progress * interval;
        const float moment = (at.progress - settings.frame.progress) * interval;
        const float thickness = metal::max(settings.thickness / settings.side, thinnest);
        const float wall = -settings.depth / settings.side - thickness;
        const Lamp lamp = Lamp::of(light);
        const Eye_ray sight = Eye_ray::through(at, settings.perspective, at.jitter);
        const uint tile = Shard_tiles::start(uint2(at.uv * at.extent) / uint(shader_transition_limit_tile), at.extent);
        const auto listed = [&](const uint start) {
            return [&, start](const auto initial, const auto step) {
                return fold(0U, uint(Shard_tiles::words), 1U, initial, [&](const uint word, const auto outer) {
                    const uint mask = tiles[start + word];
                    return fold(0U, metal::popcount(mask), 1U, Bit_walk{mask, outer}, [&](const uint, const auto walk) {
                        const Placed_shard piece = Placed_shard::at(shards, poses, 32U * word + metal::ctz(walk.left), thickness, seconds, moment);
                        return Bit_walk{walk.left & (walk.left - 1U), step(piece, walk.held)};
                    }).held;
                });
            };
        };
        const Traced<Placed_shard> found = nearest<Placed_shard>(listed(tile), sight.falling(eye_height));
        const auto shown = [&] {
            const Placed_shard piece = found.solid;
            const shader_shard& shard = *piece.shard;
            const float2 half_size = at.half_size();
            const float2 origin = (2.0F * settings.impact - 1.0F) * half_size;
            const float running = settings.rupture * interval / metal::length(half_size + metal::abs(origin));
            const float2 pane = piece.source(found.point, found.hit.face);
            const float opening = piece.loose > 0.0F ? 1.0F : ramp(seconds + moment - running * metal::distance(pane, origin), running * at.step().y);
            const float3 rim = fold(0U, metal::min(shard.corners, uint(shader_transition_limit_corners)), 1U, float3(0.0F, 0.0F, INFINITY), [&](const uint corner, const float3 held) {
                const Shard_edge edge = Shard_edge::of(shard, corner);
                const float2 border = half_size - metal::abs(float2(shard.home) + edge.middle);
                const float inside = edge.distance - metal::dot(edge.outward, pane - float2(shard.home));
                return inside < held.z && metal::min(border.x, border.y) > at.step().y ? float3(edge.outward, inside) : held;
            });
            const float width = settings.bevel / settings.side;
            const float chipped = opening * ramp(width - rim.z, width) * float(width > 0.0F && found.hit.face < 2U);
            const float2 lean = piece.loose > 0.0F ? float2(0.0F) : 2.0F * settings.settle * opening * (unit_draws(int4(int(piece.index), 0, 0, 0), branch(settings.frame.seed, 1U)).xy - 0.5F);
            const float3 surface = found.hit.face < 2U ? metal::normalize(found.hit.normal + rotated(piece.attitude, float3(rim.xy * chipped + lean, 0.0F))) : found.hit.normal;
            const auto refracted = [&] {
                constexpr float edge_on = 0.2F;
                const float2 bend = (light.ior - 1.0F) * (surface.xy - found.hit.normal.xy) * (found.point.z - wall);
                const float2 slab = thickness * (1.0F - 1.0F / light.ior) * found.hit.normal.xy;
                const float4 beyond = pictures.second(at.frame_uv(sight.point - bend - slab));
                return float4(beyond.rgb * metal::powr(metal::max(settings.edge.rgb, FLT_EPSILON), 1.0F / metal::max(metal::abs(found.hit.normal.z), edge_on)), beyond.a);
            };
            const auto faced = [&] {
                const float4 print = printed(at, settings.perspective, found, pictures.first);
                const float4 opaque = found.hit.face == 1U ? backed(print, settings.back) : print;
                const float through = settings.clarity * opening;
                return through > 0.0F ? metal::mix(opaque, refracted(), through) : opaque;
            };
            const float4 color = found.hit.face == 2U ? float4(settings.edge.rgb, 1.0F) : faced();
            const float whitened = settings.edge.a * chipped * metal::saturate(width / at.step().y);
            return lit(light, float4(metal::mix(color.rgb, settings.edge.rgb * color.a, whitened), color.a), surface, sight.toward(), 1.0F, 1.0F);
        };
        const float left = settings.clearing > 0.0F ? ramp(1.0F - at.progress, settings.clearing) : 1.0F;
        const auto bared = [&] {
            const float shade = left * shaded(listed(tile + Shard_tiles::words), lamp, float3(at.point(), wall), at.step().y);
            return dimmed(pictures.second(at.uv), 1.0F - (1.0F - shade) * (settings.reveal > 0.0F ? ramp(at.progress, settings.reveal) : 1.0F));
        };
        return !found.hit.met() ? bared() : left < 1.0F ? metal::mix(bared(), shown(), left) : shown();
    }
};

// --- [SAND]

struct Grain {
    float2 home;
    float2 place;
    float4 draw;
    bool flying;
};

template <typename Pictures>
struct Grain_field {
    enum : uint { index_bits = 24U, priorities = 255U };

    const shader_sand_transition& settings;
    const Pictures& pictures;
    Order_field<Pictures> order;
    float2 extent;

    static auto of(const shader_sand_transition& settings, const float2 extent, const Pictures& pictures) -> Grain_field {
        return {settings, pictures, Order_field<Pictures>::of(settings.order, settings.frame.seed, Transition_location{float2(0.5F), extent}, pictures), extent};
    }

    auto across() const -> uint { return uint(metal::ceil(extent.x / settings.grain)); }

    auto key(const uint2 cell, const float priority) const -> uint { return (uint(priority * float(priorities)) << index_bits) | (cell.y * across() + cell.x); }

    auto cell(const uint key) const -> uint2 {
        const uint index = metal::extract_bits(key, 0U, index_bits);
        return uint2(index % across(), index / across());
    }

    auto loose(const float2 home) const -> float { return settings.frame.progress - settings.pour * order(settings.order, Transition_location{home / extent, extent}); }

    auto grain(const uint2 cell) const -> Grain {
        const float2 home = (float2(cell) + 0.5F) * settings.grain;
        const float4 draw = unit_draws(int4(int2(cell), 0, 0), branch(settings.frame.seed, 1U));
        const float seconds = metal::max(loose(home), 0.0F) * settings.frame.shutter.interval;
        const float settling = settings.settling * metal::mix(1.0F, 2.0F * draw.x, settings.variety);
        const float response = metal::max(safe_div(settling, metal::abs(settings.gravity)), FLT_EPSILON);
        const float carried = seconds - response * (1.0F - metal::exp(-seconds / response));
        const Transition_location at{home / extent, extent};
        const auto stirred = [&] {
            const Noise_point place{float3((at.point() * settings.side + carried * settings.wind) / settings.eddy, seconds)};
            const float2 slope = gradient_differential(place, branch(settings.frame.seed, 2U)).derivative.xy;
            return settings.turbulence * seconds * float2(slope.y, -slope.x);
        };
        const float2 moved = carried * (settings.wind + float2(0.0F, metal::copysign(settling, settings.gravity))) + (settings.turbulence > 0.0F && seconds > 0.0F ? stirred() : float2(0.0F));
        return {home, home + moved * at.side() / settings.side, draw, seconds > 0.0F && settings.frame.progress < 1.0F - settings.clearing * draw.y};
    }
};

struct Sanded {
    enum : uint { least_taps = 1U };

    const shader_sand_transition& settings;
    const uint* grains;

    template <typename Pictures>
    auto operator()(const Transition_location at, const Pictures pictures) const -> float4 {
        constexpr float round_from = 3.0F;
        constexpr float flattest = 0.1F;
        const auto field = Grain_field<Pictures>::of(settings, at.extent, pictures);
        const float2 pixel = at.uv * at.extent;
        const auto stored = [&](const float2 offset) {
            const int2 place = int2(metal::floor(pixel + offset));
            return metal::all(place >= 0) && metal::all(place < int2(at.extent)) ? grains[uint(place.y) * uint(at.extent.x) + uint(place.x)] : UINT_MAX;
        };
        const uint key = stored(float2(0.0F));
        const auto flying = [&] {
            const Grain grain = field.grain(field.cell(key));
            const float2 slope = settings.grain >= round_from ? 2.0F * (pixel - grain.place) / settings.grain : 2.0F * grain.draw.zw - 1.0F;
            const float3 normal = metal::normalize(float3(slope, metal::sqrt(metal::max(1.0F - metal::length_squared(slope), flattest))));
            return lit(settings.light, pictures.first(grain.home / at.extent), normal, float3(0.0F, 0.0F, 1.0F), 1.0F, 1.0F);
        };
        const auto resting = [&] {
            constexpr uint reached = 4U;
            const float2 home = (metal::floor(pixel / settings.grain) + 0.5F) * settings.grain;
            const float2 toward = safe_normalize(settings.light.direction.xy) * settings.grain;
            const auto cast = [&] { return fold(1U, reached + 1U, 1U, 0.0F, [&](const uint step, const float held) { return held + float(stored(toward * float(step)) != UINT_MAX) / float(reached); }); };
            return field.loose(home) <= 0.0F ? pictures.first(at.uv) : dimmed(pictures.second(at.uv), settings.light.shadow * cast());
        };
        return key != UINT_MAX ? flying() : resting();
    }
};

// --- [MELT]

template <typename Pictures>
inline auto shader_melt_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    constexpr float contrast = 6.0F;
    constexpr float2 second_run(2.0F, 0.35F);
    const float2 whole = 2.0F * at.half_size();
    const float2 point = at.point() + 0.5F * whole + at.jitter * at.step();
    const float bead = metal::max(thickness, at.step().y);
    const float total = (whole.y + bead) / (1.0F - stretch) * at.progress * at.progress;
    const auto level = [&](const float frequency, const uint stream) { return gradient_noise_slope(float2(point.x * frequency, 0.5F), branch(frame.seed, stream)).xw * float2(frequency, 1.0F); };
    const float2 noise = level(runs, 0U) + second_run.y * level(second_run.x * runs, 1U);
    const float share = 1.0F / (1.0F + metal::exp(-contrast * noise.y));
    const float fallen = total * (1.0F + unevenness * share);
    const float lean = total * unevenness * contrast * share * (1.0F - share) * noise.x * (1.0F - stretch);
    const float thinning = 1.0F + fallen * stretch / whole.y;
    const float under = point.y - fallen * (1.0F - stretch);
    const float below = under * metal::rsqrt(1.0F + lean * lean);
    const auto film = [&] {
        const float curve = metal::saturate(1.0F - below / bead);
        const float2 inward = metal::normalize(float2(-lean, 1.0F));
        const float swelling = metal::clamp(thickness * runs * lean / metal::max(fallen, bead), -1.0F, 1.0F);
        const float3 normal = metal::normalize(float3(-inward * curve - float2(swelling, 0.0F), metal::sqrt(1.0F - curve * curve) + FLT_EPSILON));
        const metal::float2x2 steps(float2(1.0F, -lean / thinning) * at.pixel.x / at.extent, float2(0.0F, at.pixel.y / (thinning * at.extent.y)));
        return lit(light, pictures.first(float2(point.x, under / thinning) / whole - steps * at.jitter, steps), normal, float3(0.0F, 0.0F, 1.0F), 1.0F, 1.0F);
    };
    const auto bared = [&] {
        const Lamp lamp = Lamp::of(light);
        const float contact = safe_div(thickness * thickness, below * below + thickness * thickness);
        const float cast = lamp.shaded(thickness * metal::max(lamp.slide().y, 0.0F) + below, thickness, at.step().y);
        return dimmed(pictures.second(at.uv), metal::max(0.5F * light.shadow * light.ambient * contact, cast));
    };
    return below >= 0.0F ? film() : bared();
}

#endif
