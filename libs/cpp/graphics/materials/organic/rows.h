#pragma once

#include "anatomy.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_rows {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between rows along the spine and between neighbors of a row, at the spine") USUAL(0.0002F, 0.03F);
    float nesting PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of its length a scale reaches between those of the next row, none for upright rows and 0.5 for diamonds");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row over the one before, in neighbors, 0.5 for diagonal rows");
    float shuffle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift each row draws for itself, in neighbors, so joints across rows never line up");
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a member from its place, in its own size");
    float division PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Length over width a member keeps as its row splits into 2, then 3, 0 for rows that never split") USUAL(0.8F, 2.5F);
    float squareness PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Outline from round at 0 toward square at 1, lost with the area of members that shrink on the flank");
#ifdef __METAL_VERSION__
    auto laid() const -> bool { return metal::min(pitch.x, pitch.y) > 0.0F; }

    auto parts(const float width) const -> float { return metal::max(metal::rint(safe_div(pitch.x, pitch.y * width * division)), 1.0F); }

    template <typename Size>
    auto nearest(const Skin_place& skin, const struct Row_outline outline, const uint seed, const Size size) const -> struct Row_element;

    auto nearest(const Skin_place& skin, const uint seed) const -> struct Row_element;
#endif
} material_rows;

#ifdef __METAL_VERSION__

struct Row_outline {
    float corner = 0.0F;
    float overlap = 0.0F;
};

struct Row_element {
    Dual<2> along;
    Dual<2> across;
    Dual<2> edge;
    float2 half_extent;
    Dual<2> rear;
    Dual<2> rise;
    float4 draw;
    uint element;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Size>
inline auto material_rows::nearest(const Skin_place& skin, const Row_outline outline, const uint seed, const Size size) const -> Row_element {
    constexpr uint neighbors = 9U;
    constexpr uint stacked = 4U;
    constexpr float shortest = 1.0F / 3.0F;

    struct Contour {
        Dual<2> along;
        Dual<2> across;
        Dual<2> radius;
        Dual_vector<2, 2> outward;
    };

    struct Candidate {
        float2 offset;
        float2 half_extent;
        float width;
        uint4 words;
        float radius;
        float2 outward;
    };

    struct Boundary {
        uint neighbor;
        float gap = INFINITY;
    };

    struct Pile {
        uint home = 0U;
        Dual<2> clear = 1.0F;
        Dual<2> rise = 0.0F;
        float shown = 0.0F;
    };

    const float2 spaced(pitch);
    const float2 point(skin.along.value, skin.counted.value);
    const float2 block = metal::floor(point / spaced);
    const float2 local = metal::fma(-block, spaced, point);
    const float2 place = local / spaced;
    const Dual<2> open = 1.0F - squareness * skin.kept();
    const Dual<2> power = 2.0F / open;
    const float lengthened = spaced.x / metal::max((1.0F - nesting) * (1.0F - outline.overlap), shortest);
    const auto contour = [&](const float2 offset, const float2 half_extent, const float width) __attribute__((always_inline)) {
        const Dual<2> x = skin.along.mapped(offset.x, 1.0F);
        const Dual<2> y = skin.counted.mapped(offset.y, 1.0F) * (0.5F * (skin.width + width));
        const Dual<2> u = x / half_extent.x;
        const Dual<2> v = y / half_extent.y;
        const bool across = metal::abs(v.value) > metal::abs(u.value);
        const Dual<2> major = across ? v : u;
        const Dual<2> ratio = safe_div(across ? u : v, major);
        const Dual<2> side = power.value == 2.0F ? ratio : ratio.value != 0.0F ? ratio * exp((power - 2.0F) * log(abs(ratio))) : Dual<2>();
        const Dual<2> sum = 1.0F + ratio * side;
        const Dual<2> norm = exp(0.5F * open * log(sum));
        const Dual<2> primary = metal::sign(major.value) * norm / sum;
        const Dual<2> secondary = primary * side;
        return Contour{x, y, abs(major) * norm, {{{(across ? secondary : primary) / half_extent.x, (across ? primary : secondary) / half_extent.y}}}};
    };
    const auto shifted = [&](const float line) { return metal::fract(stagger * line + shuffle * unit_draws(int2(int(line), 0), seed).x); };
    const auto width_at = [&](const float column) { return skin.body.widened((block.y + column) * spaced.y); };
    const auto split = [&](const float column) { return parts(width_at(column)); };
    const float3 shifts(shifted(block.x - 1.0F), shifted(block.x), shifted(block.x + 1.0F));
    const auto placed = [&](const uint index) {
        const float aside = float(index % 3U) - 1.0F;
        const float near = split(metal::floor(place.y - shifts.y) + aside + 0.5F + shifts.y);
        const float step = metal::floor(place.x * near) + float(index / 3U) - 1.0F;
        const float turn = float(step >= near) - float(step < 0.0F);
        const float line = block.x + turn;
        const float shift = shifts[int(turn) + 1];
        const float column = metal::floor(place.y - shift) + aside;
        const float middle = column + 0.5F + shift;
        const float count = turn == 0.0F ? near : split(middle);
        const float part = turn < 0.0F ? count - 1.0F : turn > 0.0F ? 0.0F : step;
        const uint4 words = hashed(int4(int(line), int(block.y + column), int(part), 0), seed);
        const float4 own = unit_draws(words);
        const float2 stray = irregularity * (own.xy - 0.5F);
        const float alternate = (metal::fract(stagger * (line * (count - 1.0F) + part)) - 0.5F * stagger) * float(count > 1.0F);
        const float2 center(turn + (part + 0.5F + stray.x) / count, middle + alternate + stray.y);
        const float width = width_at(center.y);
        const float2 half_extent = 0.5F * float2(lengthened / count, width * spaced.y) * size((block + center) * spaced, own.z);
        const float2 offset = metal::fma(-center, spaced, local);
        const Contour shape = contour(offset, half_extent, width);
        return Candidate{offset, half_extent, width, words, shape.radius.value, shape.outward.value()};
    };
    const auto outlined = [&](const Candidate cell) { return contour(cell.offset, cell.half_extent, cell.width); };
    const auto measured = [&](const Dual<2> level, const Dual_vector<2, 2> rate) { return safe_div(level, length(rate[0], rate[1] + rate[0] * skin.tilt)); };
    const auto steepness = [&](const float2 rate) { return metal::length(float2(rate.x, rate.y + rate.x * skin.tilt.value)); };
    const auto cells = collected<neighbors>(placed);
    const auto closest = [&](const auto gap) {
        return unrolled<0, int(neighbors)>(Boundary{0U}, [&](const int index, const Boundary best) {
            const float distance = gap(cells[uint(index)]);
            return distance < best.gap ? Boundary{uint(index), distance} : best;
        });
    };
    const auto described = [&](const Candidate cell, const Contour home, const Dual<2> edge, const Dual_vector<2, 2> facing, const Dual<2> rise) {
        return Row_element{home.along, home.across, edge, cell.half_extent, safe_div(facing[0], length(facing)), rise, unit_draws(pcg(cell.words)), cell.words.x};
    };
    const Candidate inner = cells[closest([](const Candidate cell) { return cell.radius; }).neighbor];
    const auto abutting = [&] {
        const Boundary next = closest([&](const Candidate cell) {
            const float apart = steepness(inner.outward - cell.outward);
            return safe_div(cell.radius - inner.radius, apart, INFINITY);
        });
        const Contour home = outlined(inner);
        const Contour beside = outlined(cells[next.neighbor]);
        const auto parting = home.outward - beside.outward;
        const Dual<2> border = measured(beside.radius - home.radius, parting);
        const Dual<2> rim = measured(exp(0.5F * M_LN2_F * open * (1.0F - 2.0F * nesting - outline.corner * open)) - home.radius, home.outward);
        const bool drawn_back = outline.corner > 0.0F && inner.radius > 0.0F && rim.value < border.value;
        return described(inner, home, drawn_back ? rim : border, drawn_back ? home.outward : parting, 0.0F);
    };
    const auto shingled = [&] {
        const auto outside = [&](const Candidate cell) { return safe_div(cell.radius - 1.0F, steepness(cell.outward), -1.0F); };
        const Ranking<stacked> order = unrolled<0, int(neighbors)>(Ranking<stacked>{}, [&](const int index, const Ranking<stacked> held) {
            const Candidate cell = cells[uint(index)];
            return outside(cell) < 0.5F * skin.pixel.value ? held.met(-cell.offset.x, uint(index)) : held;
        });
        const Pile pile = unrolled<0, int(stacked)>(Pile{}, [&](const int rank, const Pile held) {
            const auto covered = [&] {
                const uint index = order.visit(uint(rank));
                const Contour shape = outlined(cells[index]);
                const Dual<2> area = shape_coverage(measured(shape.radius - 1.0F, shape.outward));
                const Dual<2> shown = held.clear * area;
                const Dual<2> lifted = saturate(0.5F + 0.5F * shape.along / cells[index].half_extent.x);
                return Pile{shown.value > held.shown ? index : held.home, held.clear * (1.0F - area), held.rise + shown * lifted, metal::max(shown.value, held.shown)};
            };
            return metal::isfinite(order.order(uint(rank))) && held.clear.value > 0.0F ? covered() : held;
        });
        const Candidate cell = pile.shown > 0.0F ? cells[pile.home] : inner;
        const Contour home = outlined(cell);
        const Dual<2> rim = measured(1.0F - home.radius, home.outward);
        const Boundary above = closest([&](const Candidate other) { return other.offset.x > cell.offset.x && other.radius > 1.0F ? outside(other) : INFINITY; });
        const auto beneath = [&] {
            const Contour front = outlined(cells[above.neighbor]);
            return described(cell, home, measured(front.radius - 1.0F, front.outward), front.outward * -1.0F, pile.rise);
        };
        return above.gap < rim.value ? beneath() : described(cell, home, rim, home.outward, pile.rise);
    };
    return outline.overlap > 0.0F ? shingled() : abutting();
}

inline auto material_rows::nearest(const Skin_place& skin, const uint seed) const -> Row_element {
    return nearest(skin, {}, seed, [](const float2, const float) { return 1.0F; });
}

#endif
