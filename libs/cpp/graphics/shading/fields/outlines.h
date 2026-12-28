#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ONE_POINT]

struct Outline_side {
    float reach MEANING("Distance to the side") = INFINITY;
    float level MEANING("Distance to its line or circle, below 0 on the inner side") = -INFINITY;
    float2 normal MEANING("Outward direction there") = 0.0F;
    float bend MEANING("Turn of that direction per meter along the side") = 0.0F;
    float2 nearest MEANING("From the nearest point of the side to here") = 0.0F;
    bool beyond MEANING("Between a bulged side and its chord") = false;
    uint index MEANING("Corner the side leads to") = 0U;

    auto turning(const Surface_location at) const -> Dual<2> {
        const float2 radial = float2(metal::dot(normal, at.dx.xy), metal::dot(normal, at.dy.xy)) * bend;
        const float2 around = float2(wedge(normal, at.dx.xy), wedge(normal, at.dy.xy)) * bend;
        return {0.0F, around, -1.0F * (Dual<2>::outer(around, radial) + Dual<2>::outer(radial, around))};
    }

    auto measured(const Surface_location at) const -> Dual<2> {
        const float2 tangent(-normal.y, normal.x);
        const float2 turn(metal::dot(tangent, at.dx.xy), metal::dot(tangent, at.dy.xy));
        return {level, float2(metal::dot(normal, at.dx.xy), metal::dot(normal, at.dy.xy)), Dual<2>::outer(turn, turn * bend)};
    }
};

struct Outline_corner {
    Dual<2> across MEANING("Distance to the outline with its corner sharp, below 0 inside");
    Dual<2> along MEANING("Distance past the corner along the nearer side");
    Dual<2> tangent MEANING("Length a rounding of radius 1 takes off each side, 0 where no corner is near");
    uint index MEANING("The corner, counted as the outline lists them") = 0U;

    auto rounded(const float radius) const -> Dual<2> {
        const Dual<2> past = along + radius * tangent;
        return past.value > 0.0F ? length(across + radius, past) - radius : across;
    }
};

struct Closed_outline {
    Outline_side first MEANING("Nearest side");
    Outline_side second MEANING("Next nearest");
    float3 last MEANING("Corner reached so far, with the bulge of the side that leaves it");
    bool inside = false;

    auto extended(const float3 next, const float2 point, const uint index) const -> Closed_outline;

    template <uint Most, typename Corner>
    static auto traced(const Steps<Most> corners, const Corner corner, const float2 point) -> Closed_outline;

    template <uint Most, typename Corner, typename Ring>
    static auto traced(const Steps<Most> corners, const Corner corner, const Ring ring, const float2 point) -> Closed_outline;

    auto side() const -> Outline_side;

    auto distance(const Surface_location at) const -> Dual<2> { return side().measured(at); }

    template <typename Inset>
    auto corner(const Surface_location at, const uint count, const Inset inset) const -> Outline_corner;

    [[gnu::always_inline]] auto corner(const Surface_location at, const uint count) const -> Outline_corner {
        return corner(at, count, [](const Dual_vector<2, 2>) { return Dual<2>(); });
    }
};

// --- [FOUR_POINTS]

struct Point_lanes {
    float4 x;
    float4 y;

    auto lane(const int index) const -> float2 { return float2(x[index], y[index]); }

    auto squared() const -> float4 { return x * x + y * y; }

    auto length() const -> float4 { return metal::sqrt(squared()); }

    auto turned() const -> Point_lanes { return {y, -x}; }

    auto dot(const Point_lanes other) const -> float4 { return x * other.x + y * other.y; }

    auto chosen(const Point_lanes other, const bool4 select) const -> Point_lanes { return {metal::select(x, other.x, select), metal::select(y, other.y, select)}; }

    static auto along(const float2 axis, const float4 step) -> Point_lanes { return {step * axis.x, step * axis.y}; }

    friend auto operator+(const Point_lanes a, const Point_lanes b) -> Point_lanes { return {a.x + b.x, a.y + b.y}; }

    friend auto operator+(const Point_lanes a, const float2 b) -> Point_lanes { return {a.x + b.x, a.y + b.y}; }

    friend auto operator-(const Point_lanes a, const Point_lanes b) -> Point_lanes { return {a.x - b.x, a.y - b.y}; }

    friend auto operator*(const Point_lanes a, const float4 b) -> Point_lanes { return {a.x * b, a.y * b}; }
};

struct Side_lanes {
    float4 squared MEANING("Square of the distance to the side") = INFINITY;
    float4 level = -INFINITY;
    Point_lanes normal = {};
    uint4 index = 0U;

    auto chosen(const Side_lanes other, const bool4 select) const -> Side_lanes {
        return {metal::select(squared, other.squared, select), metal::select(level, other.level, select), normal.chosen(other.normal, select), metal::select(index, other.index, select)};
    }
};

struct Outline_lanes {
    Side_lanes first;
    Side_lanes second;
    Point_lanes last;
    bool4 inside;

    [[gnu::always_inline]] auto extended(const Point_lanes next, const Point_lanes point, const float bulge, const uint index) const -> Outline_lanes {
        const Point_lanes chord = next - last;
        const Point_lanes offset = point - last;
        const float4 span = chord.length();
        const Point_lanes heading = chord * safe_div(float4(1.0F), span);
        const Point_lanes facing = heading.turned();
        const float4 distance = offset.dot(facing);
        const auto straight = [&] {
            const Point_lanes nearest = offset - heading * metal::clamp(offset.dot(heading), float4(0.0F), span);
            return Side_lanes{nearest.squared(), distance, facing, uint4(index)};
        };
        const auto arced = [&] {
            const float sign = metal::copysign(1.0F, bulge);
            const float square = bulge * bulge;
            const float4 radius = span * ((1.0F + square) / (4.0F * metal::abs(bulge)));
            const float4 shift = span * ((1.0F - square) / (4.0F * bulge));
            const Point_lanes spoke = offset - chord * 0.5F + facing * shift;
            const float4 radial = metal::max(spoke.length(), FLT_MIN);
            const float4 level = (offset.dot(offset - chord) + 2.0F * shift * distance) / (radial + radius);
            const Point_lanes outward = spoke * (sign / radial);
            const bool4 on_arc = outward.dot(facing) * (1.0F + square) >= 1.0F - square;
            const float4 nearest = metal::min(offset.squared(), (point - next).squared());
            return Side_lanes{metal::select(nearest, level * level, on_arc), sign * level, outward, uint4(index)};
        };
        const Side_lanes side = bulge == 0.0F ? straight() : arced();
        const bool4 crossed = ((last.y > point.y) != (next.y > point.y)) && point.x < last.x + safe_div(offset.y * chord.x, chord.y);
        const bool4 beyond = bulge != 0.0F && side.level * bulge < 0.0F && distance * bulge > 0.0F;
        const bool4 nearer = span > 0.0F && side.squared < first.squared;
        const bool4 closer = span > 0.0F && side.squared < second.squared;
        return {first.chosen(side, nearer), second.chosen(side, closer).chosen(first, nearer), next, (inside != crossed) != beyond};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SIDES]

static inline auto varying_direction(const float2 direction, const Dual<2> turn) -> Dual_vector<2, 2> {
    return {{{turn.mapped(direction.x, -direction.y, -direction.x), turn.mapped(direction.y, direction.x, -direction.y)}}};
}

static inline auto outline_side(const float3 from, const float2 to, const float2 point, const uint index) -> Outline_side {
    const float2 chord = to - from.xy;
    const float2 offset = point - from.xy;
    const float span = metal::length(chord);
    const float2 heading = safe_div(chord, float2(span));
    const float2 facing(heading.y, -heading.x);
    const float bulge = from.z;
    const auto straight = [&] {
        const float2 nearest = offset - heading * metal::clamp(metal::dot(offset, heading), 0.0F, span);
        return Outline_side{metal::length(nearest), metal::dot(offset, facing), facing, 0.0F, nearest, false, index};
    };
    const auto arced = [&] {
        const float side = metal::copysign(1.0F, bulge);
        const float squared = bulge * bulge;
        const float radius = span * (1.0F + squared) / (4.0F * metal::abs(bulge));
        const float shift = span * (1.0F - squared) / (4.0F * bulge);
        const float2 spoke = offset - 0.5F * chord + facing * shift;
        const float distance = metal::max(metal::length(spoke), FLT_MIN);
        const float level = (metal::dot(offset, offset - chord) + 2.0F * shift * metal::dot(offset, facing)) / (distance + radius);
        const float2 outward = spoke / distance;
        const bool facing_arc = metal::dot(outward, facing) * side * (1.0F + squared) >= 1.0F - squared;
        const float2 nearest = facing_arc ? level * outward : metal::dot(offset, heading) < 0.5F * span ? offset : point - to;
        return Outline_side{metal::length(nearest), side * level, side * outward, side / distance, nearest, level < 0.0F && metal::dot(offset, facing) * side > 0.0F, index};
    };
    return span > 0.0F ? bulge == 0.0F ? straight() : arced() : Outline_side{};
}

// --- [OUTLINES]

inline auto Closed_outline::extended(const float3 next, const float2 point, const uint index) const -> Closed_outline {
    const Outline_side side = outline_side(last, next.xy, point, index);
    const bool crossed = (last.y > point.y) != (next.y > point.y) && point.x < last.x + (point.y - last.y) * (next.x - last.x) / (next.y - last.y);
    const bool nearer = side.reach < first.reach;
    return {nearer ? side : first, nearer ? first : side.reach < second.reach ? side : second, next, (inside != crossed) != side.beyond};
}

template <uint Most, typename Corner>
inline auto Closed_outline::traced(const Steps<Most> corners, const Corner corner, const float2 point) -> Closed_outline {
    const Closed_outline start{{}, {}, corners.count > 0U ? corner(corners.count - 1U) : float3(0.0F), false};
    return fold(corners, start, [&](const uint index, const Closed_outline held) { return held.extended(corner(index), point, index); });
}

template <uint Most, typename Corner, typename Ring>
inline auto Closed_outline::traced(const Steps<Most> corners, const Corner corner, const Ring ring, const float2 point) -> Closed_outline {
    struct Lines {
        Closed_outline outline;
        uint first;
        uint ring;
    };

    const auto passed = [&](const uint index, const Lines held) {
        const uint own = ring(index);
        const bool opens = index == 0U || own != held.ring;
        const uint first = opens ? index : held.first;
        const Closed_outline line = opens ? with<&Closed_outline::last>(held.outline, corner(index)) : held.outline.extended(corner(index), point, index);
        const bool closes = index + 1U >= corners.count || ring(index + 1U) != own;
        return Lines{closes ? line.extended(corner(first), point, first) : line, first, own};
    };
    return fold(corners, Lines{{}, 0U, 0U}, passed).outline;
}

inline auto Closed_outline::side() const -> Outline_side {
    const float sign = inside ? -1.0F : 1.0F;
    const bool at_corner = first.reach > metal::abs(first.level) + FLT_EPSILON * first.reach;
    return with<&Outline_side::level, &Outline_side::normal, &Outline_side::bend>(
        first, sign * first.reach, first.reach > 0.0F ? first.nearest * (sign / first.reach) : first.normal, at_corner ? sign / first.reach : first.bend);
}

template <typename Inset>
[[gnu::always_inline]] inline auto Closed_outline::corner(const Surface_location at, const uint count, const Inset inset) const -> Outline_corner {
    const Dual<2> turn = first.turning(at);
    const Dual<2> shift = inset(varying_direction(first.normal, turn));
    const float ahead = (first.index + 1U) % count == second.index ? 1.0F : (second.index + 1U) % count == first.index ? -1.0F : 0.0F;
    const float sine = wedge(first.normal, second.normal);
    const auto cornered = [&] {
        const Dual<2> next = second.turning(at);
        const Dual<2> angle = next - turn;
        const float alignment = metal::clamp(metal::dot(first.normal, second.normal), -1.0F, 1.0F);
        const Dual<2> cosine = angle.mapped(alignment, -sine, -alignment);
        const Dual<2> span = abs(angle.mapped(sine, alignment, -sine));
        const Dual<2> tangent = alignment > 0.0F ? span / (1.0F + cosine) : (1.0F - cosine) / span;
        const Dual<2> x = first.measured(at) + shift;
        const Dual<2> y = second.measured(at) + inset(varying_direction(second.normal, next));
        const Dual<2> across = max(x, y);
        const Dual<2> along = ((x.value >= y.value ? y : x) - cosine * across) / span;
        return Outline_corner{across, along, tangent, ahead > 0.0F ? first.index : second.index};
    };
    return ahead * sine > metal::sqrt(FLT_EPSILON) ? cornered() : Outline_corner{.across = distance(at) + shift};
}

#endif
