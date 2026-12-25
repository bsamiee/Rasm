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

static inline auto pane_thickness(const shader_shatter_transition& settings) -> float {
    constexpr float thinnest = 0x1p-10F;
    return metal::max(settings.thickness / settings.side, thinnest);
}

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

    auto bounds() const -> Solid_bounds { return {position, shard->radius + thickness}; }

    auto cut(const shading::Ray_segment ray) const -> Solid_hit {
        const shading::Ray_segment inside{released(attitude, ray.origin - position), released(attitude, ray.direction)};
        const Solid_hit sheet = Solid_hit{}.between(inside, float3(0.0F, 0.0F, 1.0F), float2(0.0F, thickness), uint2(0U, 1U));
        const Solid_hit hit = fold(Steps<shader_transition_limit_corners>(shard->corners), sheet, [&](const uint corner, const Solid_hit held) {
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
        constexpr float farthest_eye = 64.0F;
        const shader_transition_light& light = settings.light;
        const float interval = settings.frame.shutter.interval;
        const float seconds = settings.frame.progress * interval;
        const float moment = (at.progress - settings.frame.progress) * interval;
        const float thickness = pane_thickness(settings);
        const float wall = -settings.depth / settings.side - thickness;
        const Lamp lamp = Lamp::leaving(light, at.progress);
        const Eye_ray sight = Eye_ray::through(at, settings.perspective, at.jitter);
        const uint tile = Shard_tiles::start(uint2(at.uv * at.extent) / uint(shader_transition_limit_tile), at.extent);
        const auto listed = [&](const uint start) {
            return [&, start](const auto initial, const auto step) {
                return fold(Steps<Shard_tiles::words>(), initial, [&](const uint word, const auto outer) {
                    const uint mask = tiles[start + word];
                    return fold(Steps<32U>(metal::popcount(mask)), Bit_walk{mask, outer}, [&](const uint, const auto walk) {
                        const Placed_shard piece = Placed_shard::at(shards, poses, 32U * word + metal::ctz(walk.left), thickness, seconds, moment);
                        return Bit_walk{walk.left & (walk.left - 1U), step(piece, walk.held)};
                    }).held;
                });
            };
        };
        const Traced<Placed_shard> found = nearest<Placed_shard>(listed(tile), sight.falling(farthest_eye));
        const auto shown = [&] {
            const Placed_shard piece = found.solid;
            const shader_shard& shard = *piece.shard;
            const float2 half_size = at.half_size();
            const float2 origin = (2.0F * settings.impact - 1.0F) * half_size;
            const float running = settings.rupture * interval / metal::length(half_size + metal::abs(origin));
            const float2 pane = piece.source(found.point, found.hit.face);
            const float opening = piece.loose > 0.0F ? 1.0F : ramp(seconds + moment - running * metal::distance(pane, origin), running * at.step().y);
            const float3 rim = fold(Steps<shader_transition_limit_corners>(shard.corners), float3(0.0F, 0.0F, INFINITY), [&](const uint corner, const float3 held) {
                const Shard_edge edge = Shard_edge::of(shard, corner);
                const float2 border = half_size - metal::abs(float2(shard.home) + edge.middle);
                const float inside = edge.distance - metal::dot(edge.outward, pane - float2(shard.home));
                return inside < held.z && metal::min(border.x, border.y) > at.step().y ? float3(edge.outward, inside) : held;
            });
            const float width = settings.bevel / settings.side;
            const float chipped = opening * ramp(width - rim.z, width) * float(width > 0.0F && found.hit.face < 2U);
            const float2 lean = 2.0F * settings.settle * opening * (unit_draws(int4(int(piece.index), 0, 0, 0), branch(settings.frame.seed, 1U)).xy - 0.5F);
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
    const shader_sand_transition& settings;
    const Pictures& pictures;
    Order_field<Pictures> order;
    float2 extent;
    uint across;
    uint index_bits;

    static auto of(const shader_sand_transition& settings, const float2 extent, const Pictures& pictures) -> Grain_field {
        const auto cells = uint2(metal::ceil(extent / settings.grain));
        return {
            settings,
            pictures,
            Order_field<Pictures>::of(settings.order, settings.frame.seed, Transition_location{float2(0.5F), extent}, pictures),
            extent,
            cells.x,
            32U - metal::clz(cells.x * cells.y)
        };
    }

    auto key(const uint2 cell, const float priority) const -> uint { return (uint(priority * float(UINT_MAX >> index_bits)) << index_bits) | (cell.y * across + cell.x); }

    auto cell(const uint key) const -> uint2 {
        const uint index = metal::extract_bits(key, 0U, index_bits);
        return uint2(index % across, index / across);
    }

    auto loose(const float2 home) const -> float { return settings.frame.progress - settings.pour * order(Transition_location{home / extent, extent}); }

    auto grain(const uint2 cell) const -> Grain {
        constexpr float standard_gravity = 9.80665F;
        const float2 home = (float2(cell) + 0.5F) * settings.grain;
        const float4 draw = unit_draws(int4(int2(cell), 0, 0), branch(settings.frame.seed, 1U));
        const float seconds = metal::max(loose(home), 0.0F) * settings.frame.shutter.interval;
        const float response = settings.settling / standard_gravity * metal::mix(1.0F, 2.0F * draw.x, settings.variety);
        const float carried = seconds - response * (1.0F - metal::exp(-seconds / response));
        const Transition_location at{home / extent, extent};
        const auto stirred = [&] {
            const float3 place((at.point() * settings.side + carried * settings.wind) / settings.eddy, seconds);
            const float2 slope = gradient_noise_slope(place, branch(settings.frame.seed, 2U)).xy;
            return settings.turbulence * seconds * float2(slope.y, -slope.x);
        };
        const float2 moved = carried * (settings.wind + float2(0.0F, settings.gravity * response)) + (settings.turbulence > 0.0F && seconds > 0.0F ? stirred() : float2(0.0F));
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
            const auto cast = [&] {
                return fold(Steps<reached>(), 0.0F, [&](const uint step, const float held) { return held + float(stored(toward * float(step + 1U)) != UINT_MAX) / float(reached); });
            };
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
    const float formed = metal::saturate(fallen / bead);
    const auto film = [&] {
        const float curve = formed * metal::saturate(1.0F - below / bead);
        const float2 inward = metal::normalize(float2(-lean, 1.0F));
        const float swelling = metal::clamp(thickness * runs * lean / metal::max(fallen, bead), -1.0F, 1.0F);
        const float3 normal = metal::normalize(float3(-inward * curve - float2(swelling, 0.0F), metal::sqrt(1.0F - curve * curve) + FLT_EPSILON));
        const metal::float2x2 steps(float2(1.0F, -lean / thinning) * at.pixel.x / at.extent, float2(0.0F, at.pixel.y / (thinning * at.extent.y)));
        return lit(light, pictures.first(float2(point.x, under / thinning) / whole - steps * at.jitter, steps), normal, float3(0.0F, 0.0F, 1.0F), 1.0F, 1.0F);
    };
    const auto bared = [&] {
        const Lamp lamp = Lamp::leaving(light, at.progress);
        const float contact = safe_div(thickness * thickness, below * below + thickness * thickness);
        const float cast = lamp.shaded(lamp.slide(thickness).y + below, lamp.travel(thickness), at.step().y);
        return dimmed(pictures.second(at.uv), metal::max(0.5F * lamp.depth * light.ambient * contact, cast));
    };
    return below >= 0.0F ? film() : bared();
}

#endif
