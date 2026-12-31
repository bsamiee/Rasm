#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "scene.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float hexagon_row = 0.866025404F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Piece {
    float2 center;
    float2 offset = float2(0.0F);
    int4 key = int4(0);
};

struct Even_noise {
    float frequency;
    float smoothness;
    float step;

    auto operator()(const float2 point, const uint field) const -> float {
        const float persistence = 0.5F * (1.0F - smoothness);
        const float octaves = metal::max(-metal::log2(2.0F * frequency * step), 0.0F);
        return normal_survival(fbm(point * frequency, {.detail = octaves, .roughness = persistence, .lacunarity = 2.0F}, field, frequency * step));
    }
};

// --- [OUTLINES]

struct Turn_span {
    float start;
    float reach = math_tau;

    static auto seen(const float2 half_size, const float2 origin, const float angle) -> Turn_span;

    auto operator()(const float2 point) const -> float { return metal::all(point == 0.0F) ? 0.0F : metal::fract((metal::precise::atan2(point.y, point.x) - start) / math_tau) * (math_tau / reach); }
};

struct Outline {
    float corners;
    float inset;
    float angle;

    auto turn(const float2 point) const -> float { return Turn_span{angle}(point); }

    auto operator()(const float2 point) const -> float {
        const auto facing = [&] {
            const float sector = turn(point) * corners;
            const float2 side = bearing(metal::abs(sector - metal::rint(sector)) * math_tau / corners);
            return side.x - (corners > 2.0F ? inset * side.y / metal::tan(M_PI_F / corners) : 0.0F);
        };
        return metal::length(point) * (corners > 0.0F ? facing() : 1.0F);
    }

    auto range(const float2 half_size, const float2 origin) const -> float2;
};

// --- [GROWTH]

struct Nucleation {
    float drift;
    float lag;

    static constexpr auto window(const int) -> int { return 3; }

    static constexpr auto quadratic() -> bool { return false; }

    static constexpr auto ball() -> float { return 2.0F; }

    auto limits(const int) const -> float2 { return float2(1.0F / (1.0F + metal::abs(drift)), 1.0F / (1.0F - metal::abs(drift))); }

    template <typename Number>
    auto operator()(const metal::array<Number, 2> from, const Number draw) const -> Number {
        const float free = 1.0F - drift * drift;
        const Number root = metal::sqrt(from[0] * from[0] + free * from[1] * from[1]);
        return (root + drift * from[0]) / free + lag * draw;
    }
};

struct Forks {
    float nearest;
    metal::float3x2 channels;
};

template <typename Pictures>
struct Wipe_field {
    const Pictures& pictures;
    const effect_transition_wipe& wipe;
    Outline outline;
    Outline hole;
    Turn_span sweep;
    metal::float2x2 aligned;
    float2 origin;
    float2 range;
    float reach;
    float opening;
    float step;
    float side;
    float frequency;
    uint seed;
    float seconds;

    [[gnu::always_inline]] static auto of(const effect_transition_wipe& wipe, const uint seed, const Transition_location at, const Pictures& pictures, const float seconds = 1.0F) -> Wipe_field {
        const float2 half_size = at.half_size();
        const float2 origin = (2.0F * wipe.center - 1.0F) * half_size;
        const float2 half_piece(1.0F, wipe.hexagonal != 0U ? 0.5F / hexagon_row : 1.0F);
        const Outline outline{.corners = wipe.corners, .inset = wipe.inset, .angle = wipe.angle};
        const Outline hole{.corners = wipe.cell_corners, .inset = 0.0F, .angle = wipe.cell_angle};
        return {
            .pictures = pictures,
            .wipe = wipe,
            .outline = outline,
            .hole = hole,
            .sweep = wipe.winding != 0.0F ? Turn_span::seen(half_size, origin, wipe.angle) : Turn_span{wipe.angle},
            .aligned = rotation(-wipe.angle),
            .origin = origin,
            .range = outline.range(half_size, origin),
            .reach = metal::length(half_size + metal::abs(origin)),
            .opening = wipe.cell > 0.0F ? hole.range(half_piece, float2(0.0F)).y : 1.0F,
            .step = at.step().y,
            .side = at.side,
            .frequency = 1.0F / metal::max(wipe.grain, at.step().y),
            .seed = seed,
            .seconds = seconds
        };
    }

    auto opened(const float start, const float outward) const -> float { return metal::mix(start, wipe.growth < 0.0F ? 1.0F - outward : outward, metal::abs(wipe.growth)); }

    auto outlined(const float2 point) const -> float {
        const float gauge = (outline(point) - range.x) / (range.y - range.x);
        const auto wound = [&] {
            const float arms = wipe.turns * gauge - metal::copysign(sweep(point), wipe.winding);
            return metal::mix(gauge, metal::ceil(arms) - arms, metal::abs(wipe.winding));
        };
        return wipe.winding != 0.0F ? wound() : gauge;
    }

    auto standing(const float2 point) const -> float {
        const float2 first = metal::cospi(point / side * wipe.modes);
        const float2 second = metal::cospi(point / side * wipe.modes.yx);
        const float level = first.x * first.y + (wipe.modes.x == wipe.modes.y ? 1.0F : -1.0F) * second.x * second.y;
        return 1.0F - metal::sqrt(0.5F * metal::abs(level));
    }

    auto forking(const float2 point) const -> float {
        constexpr uint deepest = 7U;
        const uint field = branch(seed, 1U);
        const float radius = metal::length(point);
        const float turn = outline.turn(point);
        const float trunks = metal::max(metal::rint(wipe.branches), 1.0F);
        const float levels = metal::clamp(metal::log2(math_tau * reach * frequency / trunks), 1.0F, float(deepest));
        const float finest = trunks * metal::exp2(levels);
        const auto forked = [&](const uint level) {
            const float share = float(level) / (levels + 1.0F);
            return reach * share * share;
        };
        const auto channel = [&](const float spokes, const float spoke, const uint level) {
            const float around = spoke - spokes * metal::floor(spoke / spokes);
            const float draw = unit_draws(int4(int(around), int(level), 0, 0), field).x;
            const float scale = frequency * metal::exp2(-0.5F * (levels - float(level)));
            const float sway = wipe.roughness * perlin_noise(float2(radius * scale, around + 0.5F), branch(field, level)) / scale;
            return float2((spoke + metal::mix(0.5F, draw, wipe.roughness)) / spokes, sway);
        };
        const auto joined = [&](const uint level, const Forks held) {
            const float spokes = trunks * metal::exp2(float(level));
            const float first = metal::floor(turn * spokes) - 1.0F;
            const float parents = metal::floor(0.5F * turn * spokes) - 1.0F;
            const float parted = level == 0U ? 1.0F : metal::smoothstep(forked(level), forked(level + 1U), radius);
            const auto grown = [&] {
                const metal::float3x2 own(channel(spokes, first, level), channel(spokes, first + 1.0F, level), channel(spokes, first + 2.0F, level));
                const auto apart = [&](const int way) __attribute__((always_inline)) {
                    const int parent = metal::clamp(int(metal::floor(0.5F * (first + float(way))) - parents), 0, 2);
                    const float2 line = metal::mix(held.channels[parent], own[way], parted);
                    return metal::abs((turn - line.x) * math_tau * radius - line.y) * spokes / finest;
                };
                return Forks{metal::min(held.nearest, metal::min3(apart(0), apart(1), apart(2))), own};
            };
            return radius < forked(level) ? held : grown();
        };
        const float distance = fold(Steps<deepest + 1U>(levels + 1.0F), Forks{INFINITY, metal::float3x2(0.0F)}, joined).nearest;
        return opened(radius / reach, metal::sqrt(metal::saturate(finest * distance / (math_tau * metal::max(radius, step)))));
    }

    auto piece(const float2 point) const -> Piece {
        const float2 place = point / wipe.cell;
        const auto scattered = [&] {
            const auto nearest = Cells<>{{}, wipe.jitter, 0.0F}(placed(place + 0.5F).branched(branch(seed, 0U))).first;
            return Piece{.center = point + nearest.from * wipe.cell, .offset = -nearest.from, .key = int4(nearest.cell, 0, 0)};
        };
        const auto regular = [&] {
            const auto rounded = [](const float2 skewed) {
                const float3 cube = float3(skewed, -skewed.x - skewed.y);
                const float3 whole = metal::round(cube);
                const float3 error = metal::abs(whole - cube);
                const bool fix_x = error.x > metal::max(error.y, error.z);
                return metal::select(whole.xy, -whole.yx - whole.z, bool2(fix_x, !fix_x && error.y > error.z));
            };
            const bool hexagonal = wipe.hexagonal != 0U;
            const float2 row = hexagonal ? float2(0.5F, hexagon_row) : float2(0.0F, 1.0F);
            const float down = place.y / row.y;
            const float2 axial(place.x - row.x * down, down);
            const float2 cell = hexagonal ? rounded(axial) : metal::rint(axial);
            const float2 center = float2(cell.x, 0.0F) + row * cell.y;
            return Piece{.center = center * wipe.cell, .offset = place - center, .key = int4(int2(cell), 0, 0)};
        };
        return wipe.cell <= 0.0F ? Piece{.center = point} : wipe.hexagonal != 0U || wipe.jitter <= 0.0F ? regular() : scattered();
    }

    auto spreading() const -> bool { return wipe.speed > 0.0F && wipe.cell > 0.0F && seconds > 0.0F; }

    auto colony(const float2 point) const {
        const float2 place = aligned * (point - origin) / float2(metal::max(wipe.stretch, 1.0F), 1.0F);
        const Even_noise noise{.frequency = frequency, .smoothness = wipe.smoothness, .step = step};
        const auto warped = [&] { return wipe.roughness * (float2(noise(place, branch(seed, 2U)), noise(place, branch(seed, 3U))) - 0.5F); };
        const float2 where = place / wipe.cell + (wipe.roughness > 0.0F ? warped() : float2(0.0F));
        const Cells<Nucleation, 1U> sites{{wipe.drift, 0.5F * wipe.scatter}, wipe.jitter, 0.0F};
        return sites(placed(where + 0.5F).branched(branch(seed, 0U))).first;
    }

    auto named(const Transition_location at) const -> float {
        constexpr int along = 1 << 12;
        const Piece held = piece(at.point());
        const auto label = [&] { return pictures.guided(metal::saturate(at.frame_uv(held.center)), false).y; };
        const int2 cell = (spreading() ? colony(at.point()).cell : held.key.xy) & (along - 1);
        return wipe.ranked != 0U ? label() : wipe.cell > 0.0F ? float(cell.y * along + cell.x + 1) : 0.0F;
    }

    auto guided(const float shape, const float2 uv) const -> float {
        const float2 light(wipe.light);
        const auto lit = [&] { return (srgb_encoded(float3(luminance(pictures.first(metal::saturate(uv))))).x - light.x) / (light.y - light.x); };
        const auto mapped = [&] {
            const float4 guide = pictures.guided(metal::saturate(uv), wipe.ranked == 0U);
            return wipe.ranked != 0U ? metal::mix(guide.z, guide.w, metal::saturate(guide.x)) : guide.x;
        };
        const auto stated = [&] { return metal::mix(shape, metal::saturate(light.x != light.y ? lit() : mapped()), wipe.influence); };
        const float level = metal::saturate(wipe.influence > 0.0F ? stated() : shape);
        const auto repeated = [&] {
            const float last = metal::ceil(wipe.repeats) - 1.0F;
            const float course = level * wipe.repeats;
            const float place = metal::min(metal::floor(course), last);
            return metal::mix(course - place, place / last, wipe.succession);
        };
        return wipe.repeats > 1.0F ? repeated() : level;
    }

    auto patterned(const Transition_location at) const -> float {
        const Piece held = piece(at.point());
        const float2 point = held.center - origin;
        const auto run = [&](const float shape) { return guided(shape, at.frame_uv(held.center)); };
        const auto roughened = [&] {
            const float plain = run(metal::any(wipe.modes > 0.0F) ? standing(aligned * point) : outlined(point));
            const float2 grained = aligned * held.center / float2(metal::max(wipe.stretch, 1.0F), 1.0F);
            const Even_noise noise{.frequency = frequency, .smoothness = wipe.smoothness, .step = step};
            return wipe.roughness > 0.0F ? metal::mix(plain, noise(grained, branch(seed, 2U)), wipe.roughness) : plain;
        };
        const float rough = wipe.branches > 0.0F ? run(forking(point)) : roughened();
        const auto drawn = [&] { return wipe.cell > 0.0F ? unit_draws(held.key, branch(seed, 3U)).x : sample_sequence(uint2(at.uv * at.extent / at.pixel), 0U, branch(seed, 3U))(0U).square.x; };
        const float strewn = wipe.scatter > 0.0F ? metal::mix(rough, drawn(), wipe.scatter) : rough;
        const float arrival = wipe.growth != 0.0F && wipe.cell > 0.0F ? opened(strewn, metal::saturate(hole(2.0F * held.offset) / opening)) : strewn;
        return arrival;
    }

    auto operator()(const Transition_location at) const -> float {
        const auto reached = [&] { return guided(colony(at.point()).order * wipe.cell / (seconds * wipe.speed), at.uv); };
        const float arrival = spreading() ? reached() : patterned(at);
        return wipe.inverted != 0U ? 1.0F - arrival : arrival;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Gauge>
static inline auto corner_range(const Gauge gauge) -> float2 {
    const float4 ends(gauge(float2(1.0F, 1.0F)), gauge(float2(-1.0F, 1.0F)), gauge(float2(1.0F, -1.0F)), gauge(float2(-1.0F, -1.0F)));
    return float2(metal::min(metal::min3(ends.x, ends.y, ends.z), ends.w), metal::max(metal::max3(ends.x, ends.y, ends.z), ends.w));
}

inline auto Turn_span::seen(const float2 half_size, const float2 origin, const float angle) -> Turn_span {
    constexpr float margin = 1e-4F;
    const auto beside = [&](const float2 corner) {
        const float2 arm = half_size * corner - origin;
        return metal::all(arm == 0.0F) ? 0.0F : metal::precise::atan2(origin.y * arm.x - origin.x * arm.y, -metal::dot(origin, arm));
    };
    const auto outside = [&] {
        const float2 ends = corner_range(beside) + float2(-margin, margin);
        return Turn_span{metal::precise::atan2(-origin.y, -origin.x) + ends.x, ends.y - ends.x};
    };
    return metal::all(metal::abs(origin) < half_size) ? Turn_span{angle} : outside();
}

inline auto Outline::range(const float2 half_size, const float2 origin) const -> float2 {
    const float2 ends = corner_range([&](const float2 corner) { return (*this)(half_size * corner - origin); });
    return float2(metal::min(ends.x, 0.0F), ends.y);
}

#endif
