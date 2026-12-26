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
    enum : uint { most_words = shader_transition_limit_shards / 32U };

    uint words;
    uint across;

    static auto of(const shader_shatter_transition& settings, const float2 extent) -> Shard_tiles {
        constexpr uint side = shader_transition_limit_tile;
        return {(metal::min(settings.shards, uint(shader_transition_limit_shards)) + 31U) / 32U, (uint(extent.x) + side - 1U) / side};
    }

    auto start(const uint2 tile) const -> uint { return 2U * words * (tile.y * across + tile.x); }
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

constexpr constant float farthest_eye = 64.0F;

static inline auto pane_thickness(const shader_shatter_transition& settings) -> float {
    constexpr float thinnest = 0x1p-10F;
    return metal::max(settings.thickness / settings.side, thinnest);
}

static inline auto pane_wall(const shader_shatter_transition& settings) -> float { return -settings.depth / settings.side - pane_thickness(settings); }

struct Shard_ray {
    shading::Ray_segment ray;
    float3 drift;

    auto at(const float time) const -> shading::Ray_segment { return {ray.origin + drift * time, ray.direction}; }
};

struct Shard_span {
    float share;
    float time;
};

struct Placed_shard {
    const shader_shard* shard;
    uint index;
    float3 position;
    float4 attitude;
    float3 velocity;
    float3 spin;
    float thickness;
    float loose;
    float half_time;

    static auto at(const shader_shard* const shards, const shader_shard_pose* const poses, const uint index, const shader_shatter_transition& settings, const float2 moments) -> Placed_shard {
        const shader_shard_pose pose = poses[index];
        const shader_shard* const shard = shards + index;
        const float loose = settings.frame.progress * settings.frame.shutter.interval - shard->release;
        const float2 flown = metal::max(loose + moments, 0.0F) - metal::max(loose, 0.0F);
        const float middle = 0.5F * (flown.x + flown.y);
        const float3 pull(0.0F, shard->fall * middle, 0.0F);
        return {
            .shard = shard,
            .index = index,
            .position = float3(pose.position) + middle * (float3(pose.velocity) + 0.5F * pull),
            .attitude = quaternion_product(quaternion_about(middle * float3(pose.spin)), float4(pose.attitude)),
            .velocity = float3(pose.velocity) + pull,
            .spin = float3(pose.spin),
            .thickness = pane_thickness(settings),
            .loose = loose + 0.5F * (moments.x + moments.y),
            .half_time = 0.5F * (flown.y - flown.x)
        };
    }

    auto after(const float time) const -> Placed_shard {
        return {shard, index, position + velocity * time, quaternion_product(quaternion_about(spin * time), attitude), velocity, spin, thickness, loose + time, 0.0F};
    }

    auto bounds() const -> Solid_bounds {
        const float sweep = half_time * (metal::length(velocity) + 0.5F * shard->fall * half_time);
        return {position, shard->radius + thickness + sweep, sweep};
    }

    auto breadth(const float3 direction) const -> float { return thickness + 2.0F * shard->radius * metal::abs(released(attitude, direction).z); }

    auto plane(const uint side) const -> float4 {
        const auto edged = [&] {
            const Shard_edge edge = Shard_edge::of(*shard, side - 2U);
            return float4(edge.outward, 0.0F, edge.distance);
        };
        return side < 2U ? float4(0.0F, 0.0F, 1.0F - 2.0F * float(side), thickness * float(side)) : edged();
    }

    template <typename Held, typename Step>
    auto sides(const Held initial, const Step step) const -> Held {
        return fold(Steps<shader_transition_limit_corners + 2U>(shard->corners + 2U), initial, [&](const uint side, const Held held) { return step(side, plane(side), held); });
    }

    auto met(const shading::Ray_segment ray) const -> Shard_ray {
        const float3 offset = ray.origin - position;
        const float3 closest = offset - ray.direction * (metal::dot(offset, ray.direction) / metal::length_squared(ray.direction));
        return {{released(attitude, offset), released(attitude, ray.direction)}, -released(attitude, velocity + metal::cross(spin, closest))};
    }

    auto struck(const shading::Ray_segment inside) const -> Solid_hit {
        const Solid_hit hit = sides(Solid_hit{}, [&](const uint side, const float4 plane, const Solid_hit held) { return held.cut(inside, plane.xyz, plane.w, metal::min(side, 2U)); });
        return {rotated(attitude, hit.normal), hit.near, hit.far, hit.slant, hit.face};
    }

    auto cut(const shading::Ray_segment ray) const -> Solid_hit { return struck(met(ray).ray); }

    auto gap(const Shard_ray ray, const float time) const -> float2 {
        const shading::Ray_segment inside = ray.at(time);
        const auto narrowed = [&](const uint, const float4 plane, const float4 held) {
            const float rate = metal::dot(plane.xyz, inside.direction);
            const float2 crossed = float2(plane.w - metal::dot(plane.xyz, inside.origin), -metal::dot(plane.xyz, ray.drift)) / rate;
            return float4(rate < 0.0F && crossed.x > held.x ? crossed : held.xy, rate > 0.0F && crossed.x < held.z ? crossed : held.zw);
        };
        const float4 ends = sides(float4(-INFINITY, 0.0F, INFINITY, 0.0F), narrowed);
        return ends.zw - ends.xy;
    }

    auto crossing_span(const Shard_ray ray, const float draw) const -> Shard_span {
        const auto end = [&](const float side) {
            const auto nearer = [&](const uint, const float time) {
                const float2 open = gap(ray, time);
                return open.x >= 0.0F ? time : side * open.y < 0.0F ? time - open.x / open.y : -side * INFINITY;
            };
            return fold(Steps<3U>(), side * half_time, nearer, [&](const float time) { return metal::abs(time) <= half_time; });
        };
        const auto swept = [&] {
            const float2 ends(end(-1.0F), end(1.0F));
            return ends.y > ends.x ? Shard_span{.share = (ends.y - ends.x) / (2.0F * half_time), .time = metal::mix(ends.x, ends.y, draw)} : Shard_span{.share = 0.0F, .time = 0.0F};
        };
        return half_time > 0.0F ? swept() : Shard_span{.share = 1.0F, .time = 0.0F};
    }

    auto source(const float3 point, const uint) const -> float2 { return float2(shard->home) + released(attitude, point - position).xy; }
};

struct Shard_layer {
    uint index;
    float near;
    Shard_span span;
};

struct Shard_layers {
    Shard_layer front;
    Shard_layer behind;

    auto with(const Shard_layer layer) const -> Shard_layers { return layer.near < front.near ? Shard_layers{layer, front} : layer.near < behind.near ? Shard_layers{front, layer} : *this; }
};

struct Shard_light {
    float4 color;
    float left;
};

struct Shard_list {
    enum : uint { most = 192U };

    metal::array<ushort, most> pieces;
    uint count = 0U;

    auto add(const uint piece) -> void {
        pieces[metal::min(count, uint(most) - 1U)] = ushort(piece);
        count = metal::min(count + 1U, uint(most));
    }
};

struct Shard_walk {
    Shard_layers layers{{.index = 0U, .near = INFINITY, .span = {.share = 0.0F, .time = 0.0F}}, {.index = 0U, .near = INFINITY, .span = {.share = 0.0F, .time = 0.0F}}};
    float shade = 0.0F;
    metal::float2x4 sum = metal::float2x4(0.0F);
};

struct Shattered {
    enum : uint { least_taps = 4U, visits = 64U, slabs = 2U, most_pairs = 768U };

    const shader_shatter_transition& settings;
    const shader_shard* shards;
    const shader_shard_pose* poses;
    const uint* tiles;

    auto placed(const uint index, const float2 progress) const -> Placed_shard {
        return Placed_shard::at(shards, poses, index, settings, (progress - settings.frame.progress) * settings.frame.shutter.interval);
    }

    template <typename Reached>
    [[gnu::always_inline]] auto listed(const uint start, const uint words, const Reached reached) const -> Shard_list {
        Shard_list found;
        each(Steps<Shard_tiles::most_words>(words), [&](const uint word) {
            const uint mask = tiles[start + word];
            fold(Steps<32U>(metal::popcount(mask)), mask, [&](const uint, const uint left) {
                const uint index = 32U * word + metal::ctz(left);
                return (reached(index) ? found.add(index) : void(), left & (left - 1U));
            });
        });
        return found;
    }

    template <typename Pictures>
    auto drawn(const Transition_location at, const Shard_layers layers, const float shade, const Pictures& pictures) const -> float4 {
        const shader_transition_light& light = settings.light;
        const float interval = settings.frame.shutter.interval;
        const float seconds = at.progress * interval;
        const float wall = pane_wall(settings);
        const Eye_ray sight = Eye_ray::through(at, settings.perspective, at.jitter);
        const shading::Ray_segment falling = sight.falling(farthest_eye);
        const auto shown = [&](const Shard_layer layer) {
            const Placed_shard early = placed(layer.index, at.exposed());
            const Placed_shard piece = early.after(layer.span.time);
            const Traced<Placed_shard> found{piece, early.struck(early.met(falling).at(layer.span.time)), falling.origin + layer.near * falling.direction};
            const shader_shard& shard = *piece.shard;
            const float2 half_size = at.half_size();
            const float2 origin = (2.0F * settings.impact - 1.0F) * half_size;
            const float running = settings.rupture * interval / metal::length(half_size + metal::abs(origin));
            const float2 pane = piece.source(found.point, found.hit.face);
            const float opening = piece.loose > 0.0F ? 1.0F : ramp(seconds - running * metal::distance(pane, origin), running * at.step().y);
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
                const float2 slab = piece.thickness * (1.0F - 1.0F / light.ior) * found.hit.normal.xy;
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
        const float held = settings.clearing > 0.0F ? ramp(1.0F - at.progress, settings.clearing) : 1.0F;
        const Shard_light gathered = fold(Steps<2U>(), Shard_light{float4(0.0F), 1.0F}, [&](const uint depth, const Shard_light sum) {
            const Shard_layer layer = depth == 0U ? layers.front : layers.behind;
            const float share = sum.left * held * layer.span.share;
            return share > 0.0F ? Shard_light{sum.color + share * shown(layer), sum.left - share} : sum;
        });
        const float open = settings.reveal > 0.0F ? ramp(at.progress, settings.reveal) : 1.0F;
        return gathered.left > 0.0F ? gathered.color + gathered.left * dimmed(pictures.second(at.uv), 1.0F - (1.0F - held * shade) * open) : gathered.color;
    }

    template <typename Shots, typename Pictures>
    [[gnu::always_inline]] auto exposed(const Shots shots, const Pictures pictures) const -> metal::float2x4 {
        const Transition_location middle = shots.at;
        const float footprint = middle.step().y;
        const float wall = pane_wall(settings);
        const float3 bared(middle.point(), wall);
        const Shard_tiles lists = Shard_tiles::of(settings, middle.extent);
        const uint tile = lists.start(uint2(middle.uv * middle.extent) / uint(shader_transition_limit_tile));
        const float2 progress = shots.span();
        const shading::Ray_segment eye = Eye_ray::through(middle, settings.perspective, float2(0.0F)).falling(farthest_eye);
        const Lamp lamp = Lamp::of(settings.light);
        const Shard_list seen = listed(tile, lists.words, [&](const uint index) {
            const Solid_bounds bounds = placed(index, progress).bounds();
            return bounds.passed(eye).margin > -footprint * metal::max(1.0F - settings.perspective * (bounds.center.z - bounds.radius), 0.0F);
        });
        const Shard_list casting =
            listed(tile + lists.words, lists.words, [&](const uint index) { return lamp.reached(placed(index, progress).bounds().passed({bared, lamp.direction}), footprint) > 0.0F; });
        const uint rounds = metal::max3(seen.count, casting.count, 1U);
        const Shots held = Shots::of(settings.frame, middle, most_pairs / rounds);
        const auto walked = [&](const uint round, const Shard_walk walk) {
            const uint piece = round % rounds;
            const uint shot = round / rounds;
            const Transition_location at = held(shot);
            const auto crossed = [&] {
                const Placed_shard shard = placed(seen.pieces[piece], at.exposed());
                const shading::Ray_segment falling = Eye_ray::through(at, settings.perspective, at.jitter).falling(farthest_eye);
                const auto met = [&] {
                    const Shard_ray ray = shard.met(falling);
                    const Shard_span span = shard.crossing_span(ray, at.lens.x);
                    const Solid_hit hit = shard.struck(ray.at(span.time));
                    const bool before = hit.met() && falling.origin.z + hit.near * falling.direction.z > wall && span.share > 0.0F;
                    return before ? walk.layers.with({shard.index, hit.near, span}) : walk.layers;
                };
                return shard.bounds().passed(falling).margin >= 0.0F ? met() : walk.layers;
            };
            const auto cast = [&] {
                const Placed_shard shard = placed(casting.pieces[piece], at.exposed());
                return metal::max(walk.shade, shaded([&](const float none, const auto step) { return step(shard, none); }, Lamp::leaving(settings.light, at.progress), bared, footprint));
            };
            const Shard_layers layers = piece < seen.count ? crossed() : walk.layers;
            const float shade = piece < casting.count ? cast() : walk.shade;
            const auto finished = [&] { return with<&Shard_walk::sum>(Shard_walk{}, walk.sum + held.weighed(shot, drawn(at, layers, shade, pictures))); };
            return piece + 1U < rounds ? Shard_walk{layers, shade, walk.sum} : finished();
        };
        return fold(Steps<most_pairs>(held.count() * rounds), Shard_walk{}, walked).sum;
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

    [[gnu::always_inline]] static auto of(const shader_sand_transition& settings, const float2 extent, const Pictures& pictures) -> Grain_field {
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
    enum : uint { least_taps = 1U, visits = 8U, slabs = 0U };

    const shader_sand_transition& settings;
    const uint* grains;

    template <typename Pictures>
    [[gnu::always_inline]] auto operator()(const Transition_location at, const Pictures pictures) const -> float4 {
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

    template <typename Shots, typename Pictures>
    [[gnu::always_inline]] auto exposed(const Shots shots, const Pictures pictures) const -> metal::float2x4 {
        return metal::float2x4((*this)(shots.at, pictures), float4(1.0F));
    }
};

// --- [MELT]

template <typename Pictures>
[[gnu::always_inline]] inline auto shader_melt_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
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
