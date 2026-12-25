#pragma once

#ifdef __METAL_VERSION__
#include "fields.h"
#include "gradient_noise.h"
#include "procedural.h"
#include "surface_location.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Strewing {
    float share;
    float size;
    float least = 1.0F;
    float ratio = 0.5F;
    float falloff = 1.0F;
    uint levels = 1U;
    float spacing = 0.0F;
};

struct Strewn_level {
    float share;
    float size;
    float seen;
    float radius;
    float spread;

    auto covered() const -> Dual<2> {
        const float area = 1.0F - metal::exp(-share);
        return Dual<2>(area, float2(0.0F), metal::float2x2(0.0F), area * (1.0F - area)) * (1.0F - seen);
    }

    auto bowls(const float rise) const -> Dual<2> {
        const float unseen = share * (1.0F - seen);
        return {0.5F * unseen * rise * radius, float2(0.0F), metal::float2x2(0.0F), 0.0F, 2.0F * unseen * rise * rise * spread};
    }
};

struct Disc_moments {
    metal::float2x2 pixel;
    float2 first;
    float2 rate;
    float area;
    float second;

    auto operator+(const Disc_moments b) const -> Disc_moments { return {pixel, first + b.first, rate + b.rate, area + b.area, second + b.second}; }

    auto across(const float2 slope) const -> float2 { return slope * pixel; }

    auto spread() const -> float { return 0.5F * (metal::length_squared(pixel[0]) + metal::length_squared(pixel[1])); }

    auto covered() const -> Dual<2> { return {area, across(rate), metal::float2x2(0.0F), area * (1.0F - area)}; }

    auto bowl() const -> Dual<2> {
        return {area - second, across(-2.0F * first), metal::float2x2(0.0F), 0.0F, 4.0F * metal::max(second - metal::length_squared(first), 0.0F) * spread()};
    }
};

template <int L>
struct Strewn {
    Dual_vector<L, 2> local;
    float radius;
    float4 draw;
    uint4 words;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DISCS]

static inline auto disc_moments(const float2 at, const float2 dx, const float2 dy) -> Disc_moments {
    constexpr float thinnest = 0x1p-6F;
    const metal::float2x2 pixel(dx, dy);
    const float handed = metal::copysign(1.0F, metal::determinant(pixel));
    const bool wide = metal::length_squared(dx) >= metal::length_squared(dy);
    const float2 longer = wide ? dx : dy;
    const float thin = thinnest * metal::length_squared(longer) - metal::abs(metal::determinant(pixel));
    const float2 pad = metal::max(thin, 0.0F) / metal::max(metal::length_squared(longer), FLT_MIN) * (wide ? handed : -handed) * float2(-longer.y, longer.x);
    const metal::float2x2 sides(dx + (wide ? float2(0.0F) : pad), dy + (wide ? pad : float2(0.0F)));
    const metal::float2x2 turned = handed > 0.0F ? sides : metal::float2x2(sides[1], sides[0]);
    const Disc_moments none{pixel, float2(0.0F), float2(0.0F), 0.0F, 0.0F};
    const auto corner = [&](const uint index) { return turned * (float2(((index + 1U) >> 1U) & 1U, (index >> 1U) & 1U) - 0.5F); };
    const auto triangle = [&](const float2 u, const float2 v) {
        const float doubled = wedge(u, v);
        const float2 offset = doubled * (u + v) / 6.0F;
        const float area = 0.5F * doubled;
        return Disc_moments{pixel, at * area + offset, float2(0.0F), area, metal::length_squared(at) * area + 2.0F * metal::dot(at, offset) + doubled * (metal::dot(u, u + v) + metal::length_squared(v)) / 12.0F};
    };
    const auto arc = [&](const float2 a, const float2 b) {
        constexpr float narrow = 0.25F;
        const float2 from = safe_normalize(a);
        const float2 to = safe_normalize(b);
        const float2 normal(to.y - from.y, from.x - to.x);
        const float angle = metal::precise::atan2(wedge(from, to), metal::dot(from, to));
        const float squared = angle * angle;
        const float sine = metal::sin(angle);
        const float2 segment = metal::abs(angle) < narrow ? angle * squared * (float2(1.0F / 12.0F) - squared / float2(240.0F, 80.0F))
                                                         : float2(0.5F * (angle - sine), 0.25F * angle - sine * (2.0F + metal::cos(angle)) / 12.0F);
        return triangle(from - at, to - at) + Disc_moments{pixel, normal * metal::length_squared(normal) / 12.0F, -normal, segment.x, segment.y};
    };
    const auto walked = [&](const uint index, const Disc_moments sum) {
        const float2 start = corner(index);
        const float2 edge = corner(index + 1U) - start;
        const float2 a = at + start;
        const float2 b = a + edge;
        const float squared = metal::length_squared(edge);
        const float middle = -metal::dot(a, edge) / squared;
        const float miss = wedge(a, edge);
        const float half_chord = metal::sqrt(metal::max(squared - miss * miss, 0.0F)) / squared;
        const float first = metal::saturate(middle - half_chord);
        const float last = metal::saturate(middle + half_chord);
        const float2 enter = start + first * edge;
        const float2 leave = start + last * edge;
        const auto crossed = [&] { return (first > 0.0F ? arc(a, at + enter) : none) + triangle(enter, leave) + (last < 1.0F ? arc(at + leave, b) : none); };
        return sum + (last > first ? crossed() : arc(a, b));
    };
    const float reach = 0.5F * (metal::length(turned[0]) + metal::length(turned[1]));
    const float distance = metal::length(at);
    const auto cut = [&] {
        const Disc_moments sum = fold(Steps<4>(), none, walked);
        const float scale = 1.0F / metal::determinant(turned);
        return Disc_moments{pixel, sum.first * scale, sum.rate * scale, metal::saturate(sum.area * scale), sum.second * scale};
    };
    const auto whole = [&] { return Disc_moments{pixel, at, float2(0.0F), 1.0F, distance * distance + (metal::length_squared(dx) + metal::length_squared(dy)) / 12.0F}; };
    return distance >= 1.0F + reach ? none : distance <= 1.0F - reach ? whole() : cut();
}

template <int L>
static inline auto disc_moments(const Strewn<L> element) -> Disc_moments {
    return disc_moments(float2(element.local[0].value, element.local[1].value), float2(element.local[0].slope.x, element.local[1].slope.x), float2(element.local[0].slope.y, element.local[1].slope.y));
}

// --- [STREWING]

template <int L, typename State, typename Paint, typename Merge>
static inline auto strewn(const Strewing law, const Surface_location at, const uint field, const State empty, const Paint paint, const Merge merged) -> State {
    constexpr uint most_levels = 16U;
    constexpr uint most_members = 16U;
    constexpr uint most_cells = 3U;
    constexpr float cell_width = 1.25F;
    constexpr float ball = L > 2 ? M_PI_F / 6.0F : M_PI_F / 4.0F;
    const Steps<most_levels> levels(law.levels);
    const bool spaced = law.spacing > 0.0F;
    const auto moment = [&](const int power) {
        const float order = float(power + 1);
        return law.least < 1.0F ? (1.0F - metal::powr(law.least, order)) / (order * (1.0F - law.least)) : 1.0F;
    };
    const float filled = ball * moment(L) / metal::powr(cell_width, float(L));
    const float widest = 0.5F * moment(3) / moment(2);
    const float whole = law.falloff == 1.0F ? float(levels.count) : (1.0F - metal::powr(law.falloff, float(levels.count))) / (1.0F - law.falloff);
    const float pixel = at.footprint();
    const float spread = 0.5F * (metal::length_squared(at.dx) + metal::length_squared(at.dy));
    return fold(Steps<most_levels>(spaced || law.share > 0.0F ? levels.count : 0U), empty, [&](const uint level, const State held) {
        const float size = law.size * metal::powr(law.ratio, float(level));
        const float side = cell_width * size;
        const float share = (spaced ? filled * metal::powr(side / law.spacing, float(L)) : law.share / whole) * metal::powr(law.falloff, float(level));
        const Strewn_level sieve{share, size, noise_visibility(pixel / size), widest * size, spread};
        const float margin = M_SQRT1_2_F * pixel;
        const uint stream = branch(field, level);
        const float count = sieve.share / filled;
        const Steps<most_members> members(metal::ceil(count));
        const float chance = metal::min(count / float(members.count), 1.0F);
        const float reach = metal::min((0.5F * size + margin) / side, 1.0F);
        const auto point = lanes_of<L, float>([&](const int axis) { return at.point[axis] / side; });
        const auto lattice = lattice_at(point - reach);
        const auto cells = metal::min(metal::vec<uint, L>(lattice.local + 2.0F * reach) + 1U, most_cells);
        const uint around = unrolled<0, L>(1U, [&](const int axis, const uint held_cells) { return held_cells * cells[axis]; });
        const auto placed = [&](const uint index, const State state) {
            const auto offset_cell = lanes_of<L, int>([&](const int axis) { return int(index / (axis > 0 ? cells[0] : 1U) / (axis > 1 ? cells[1] : 1U) % cells[axis]); });
            const auto cell = lattice.neighbor(offset_cell);
            const uint4 words = hashed(int4(cell[0], cell[1], L > 2 ? cell[L - 1] : 0, int(index / around)), stream);
            const float4 draw = unit_draws(words);
            const float4 own = unit_draws(pcg(words));
            const auto offset = (lattice.local + reach - metal::vec<float, L>(offset_cell) - lanes_of<L, float>([&](const int axis) { return draw[axis]; })) * side;
            const float radius = 0.5F * size * metal::mix(law.least, 1.0F, draw.w);
            const auto painted = [&] {
                const auto axes = Dual_vector<L, 2>::made([&](const int axis) { return Dual<2>(offset[axis], float2(at.dx[axis], at.dy[axis])) * (1.0F / radius); });
                return paint(state, Strewn<L>{axes, radius, float4(own.x / chance, own.yzw), words});
            };
            return own.x < chance && metal::length(offset) < radius + margin ? painted() : state;
        };
        const State drawn = fold(Steps<(L > 2 ? 27U : 9U) * most_members>(sieve.seen > 0.0F ? members.count * around : 0U), empty, placed);
        return merged(held, drawn, sieve);
    });
}

#endif
