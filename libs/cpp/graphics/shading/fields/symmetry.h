#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "repeats.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { plane_symmetry_turns = 64 };

#ifdef __METAL_VERSION__
constexpr constant uint pattern_most_moves = 12U;
constexpr constant uint pattern_most_visits = 1024U;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct plane_symmetry {
    uint32_t turns PARAMETER(
        parameter_unit_one, 1, plane_symmetry_turns, "Turns about the origin that bring the pattern onto itself: 1, 2, 3, 4 or 6 where it repeats across a plane, any number in a rosette");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 where a reflection brings it onto itself too");
    float axis PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of the line it is reflected in");
    packed_float2 glide PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shares of both steps of the pattern a reflection also moves it by");
} plane_symmetry;

static_assert(sizeof(plane_symmetry) == 20U && alignof(plane_symmetry) == 4U);

#ifdef __METAL_VERSION__

struct Pattern_copy {
    metal::float2x2 axes;
    metal::float2x2 inverse;
    float2 origin;
    int2 step;
    uint turn;
    float mirrored;

    auto placed(const float2 own) const -> float2 { return origin + axes * own; }

    template <typename Point>
    [[gnu::always_inline]] auto within(const Point& at) const -> Point {
        return inverse * (at - origin);
    }

    template <typename Corner>
    [[gnu::always_inline]] auto outlined(const uint count, const Corner corner) const {
        return [=, own = *this](const uint index) {
            const bool turned = own.mirrored < 0.0F;
            const float3 place = corner(turned ? count - 1U - index : index);
            const float bulge = turned ? corner((2U * count - 2U - index) % count).z : place.z;
            return float3(own.placed(place.xy), bulge);
        };
    }

    auto key(const uint figure, const uint field) const -> uint4 { return pcg(uint4(as_type<uint2>(step), metal::insert_bits(turn, figure, 8U, 24U), field)); }
};

struct Pattern_cell {
    Pattern_copy own;
    Pattern_copy beside;
    float2 middle;
    float2 wall;
    float reach;

    template <typename Point>
    [[gnu::always_inline]] auto distance(const Point& at) const {
        using metal::dot;
        return reach - dot(at - middle, wall);
    }
};

struct Pattern_figure {
    float2 middle;
    float2 half_extent;
    bool piece;
};

struct Pattern_move {
    metal::float2x2 axes;
    float2 shift;

    auto operator()(const float2 own) const -> float2 { return axes * own + shift; }
};

struct Repeating_pattern {
    plane_symmetry symmetry;
    Repeating_lattice lattice;
    metal::float2x2 strain;
    metal::float2x2 shortest;
    metal::float2x2 shares;
    float2 glide;
    bool2 open;

    // --- [MOVES]

    auto turns() const -> uint { return metal::max(symmetry.turns, 1U); }

    auto order() const -> uint { return turns() << uint(symmetry.mirrored != 0U); }

    auto move(const uint turn) const -> Pattern_move {
        const float share = 2.0F * float(turn % turns()) / float(turns());
        const metal::float2x2 turned = strain * rotation(float2(metal::cospi(share), metal::sinpi(share)));
        const float2 line = bearing(2.0F * symmetry.axis);
        return turn < turns() ? Pattern_move{turned, float2(0.0F)} : Pattern_move{turned * metal::float2x2(line, float2(line.y, -line.x)), turned * glide};
    }

    auto copy(const Pattern_move made, const uint turn, const int2 step) const -> Pattern_copy {
        const float2 along = made.axes[0];
        const float2 up = made.axes[1];
        const metal::float2x2 inverse = metal::float2x2(float2(up.y, -along.y), float2(-up.x, along.x)) * (1.0F / wedge(along, up));
        return {made.axes, inverse, lattice.cell * float2(step) + made.shift, lattice.wrapped(step), turn, turn < turns() ? 1.0F : -1.0F};
    }

    auto copy(const uint turn, const int2 step) const -> Pattern_copy { return copy(move(turn), turn, step); }

    // --- [CELLS]

    auto nearest(const float2 middle, const float2 point) const -> Pattern_copy {
        const int2 site = home(point);
        return lifted(site, closest(middle, point - lattice.cell * float2(site)));
    }

    auto cell(const float2 middle, const float2 point) const -> Pattern_cell {
        struct Wall {
            Spot spot;
            float2 normal;
            float reach;
            float distance;
        };

        const int2 site = home(point);
        const float2 local = point - lattice.cell * float2(site);
        const Spot own = closest(middle, local);
        const float least = 0x1p-10F * metal::length(metal::all(open) ? middle : shortest[0]);
        const auto walled = [&](const uint index, const Wall held) {
            const Spot next = spot<3U>(middle, own.middle, index);
            const float2 apart = next.middle - own.middle;
            const float span = metal::length(apart);
            const float2 normal = safe_div(apart, float2(span));
            const float distance = 0.5F * span - metal::dot(local - own.middle, normal);
            return span > least && distance < held.distance ? Wall{next, normal, 0.5F * span, distance} : held;
        };
        const Wall wall = fold(spots<3U>(), Wall{own, 0.0F, INFINITY, INFINITY}, walled);
        return {lifted(site, own), lifted(site, wall.spot), lattice.cell * float2(site) + own.middle, wall.normal, wall.reach};
    }

    auto course(const float2 point) const -> Pattern_cell {
        const int2 site = home(point);
        const float2 local = point - lattice.cell * float2(site);
        const float2 along = lattice.cell[0];
        const float width = metal::length(along);
        const float area = metal::determinant(lattice.cell);
        const float2 size(width, metal::abs(area) / width);
        const metal::float2x2 sides(along / width, float2(-along.y, along.x) * (metal::sign(area) / width));
        const auto passed = [&](const float row) { return metal::dot(local - row * lattice.cell[1], sides[0]) / width; };
        const float column = metal::floor(passed(0.0F));
        const float2 inside(passed(0.0F) - column, metal::dot(local, sides[1]) / size.y);
        const float2 toward = metal::select(float2(-1.0F), float2(1.0F), inside > 0.5F);
        const float2 reach = metal::min(inside, 1.0F - inside) * size;
        const bool beside = reach.x <= reach.y;
        const float2 next = beside ? float2(column + toward.x, 0.0F) : float2(metal::floor(passed(toward.y)), toward.y);
        const int lane = int(!beside);
        return {
            copy(0U, site + int2(int(column), 0)),
            copy(0U, site + int2(next)),
            lattice.cell * (float2(site) + float2(column, 0.0F)) + sides * (0.5F * size),
            toward[lane] * sides[lane],
            0.5F * size[lane]
        };
    }

    // --- [COPIES]

    template <typename T, typename Visit>
    [[gnu::always_inline]] auto copies(const Pattern_figure figure, const float2 point, const float reach, const T start, const Visit visit) const -> T {
        struct Row {
            Pattern_move made;
            uint turn;
            int row;
            int last;
            int first;
            uint count;
            uint order;

            auto pending() const -> bool { return row < last || turn + 1U < order; }
        };

        const int2 site = home(point);
        const float2 local = point - lattice.cell * float2(site);
        const float2 along = lattice.cell[0];
        const float2 up = lattice.cell[1];
        const float area = wedge(along, up);
        const auto whole = [](const float2 span, const bool once) {
            const float2 ends(metal::ceil(span.x), metal::floor(span.y));
            return once ? float2(metal::max(ends.x, 0.0F), metal::min(ends.y, 0.0F)) : ends;
        };
        const auto span = [](const float offset, const float step, const float half_width) {
            const float2 ends = safe_div(offset + float2(-half_width, half_width), float2(step));
            return step == 0.0F ? float2(-INFINITY, INFINITY) : float2(metal::min(ends.x, ends.y), metal::max(ends.x, ends.y));
        };
        const auto entered = [&](const Row held) __attribute__((always_inline)) {
            const bool further = held.row < held.last;
            const uint turn = further ? held.turn : held.turn + 1U;
            const Pattern_move made = further ? held.made : move(turn);
            const float2 half_extent = metal::abs(made.axes[0]) * figure.half_extent.x + metal::abs(made.axes[1]) * figure.half_extent.y + reach;
            const float2 offset = local - made(figure.middle);
            const float middle = wedge(along, offset) / area;
            const float spread = metal::dot(metal::abs(along.yx), half_extent) / metal::abs(area);
            const float2 rows = whole(float2(middle - spread, middle + spread), open.y);
            const int row = further ? held.row + 1 : int(rows.x);
            const bool met = further || (rows.x <= rows.y && !(figure.piece && visited(figure, made, turn)));
            const float2 from = offset - float(row) * up;
            const float2 across = span(from.x, along.x, half_extent.x);
            const float2 above = span(from.y, along.y, half_extent.y);
            const float2 columns = whole(float2(metal::max(across.x, above.x), metal::min(across.y, above.y)), open.x);
            return Row{made, turn, row, met ? int(rows.y) : row, int(columns.x), met ? Steps<pattern_most_visits>(columns.y - columns.x + 1.0F).count : 0U, held.order};
        };
        const auto stepped = [&](const Row held, const uint item, const T state)
                                 __attribute__((always_inline)) { return visit(state, copy(held.made, held.turn, site + int2(held.first + int(item), held.row))); };
        return fold_sources(Steps<pattern_most_visits>(), Row{.made = {}, .turn = ~0U, .row = 0, .last = 0, .first = 0, .count = 0U, .order = order()}, start, entered, stepped);
    }

private:
    struct Spot {
        uint turn;
        float2 moved;
        float2 middle;
    };

    auto home(const float2 point) const -> int2 { return int2(metal::select(metal::floor(lattice.inverse * point), float2(0.0F), open)); }

    auto lifted(const int2 site, const Spot spot) const -> Pattern_copy { return copy(spot.turn, site + int2(metal::rint(lattice.inverse * spot.moved))); }

    template <uint Side>
    auto spots() const -> Steps<pattern_most_moves * Side * Side> {
        return Steps<pattern_most_moves * Side * Side>((metal::all(open) ? order() / turns() : order()) * Side * Side);
    }

    template <uint Side>
    auto spot(const float2 own, const float2 aim, const uint index) const -> Spot {
        constexpr uint window = Side * Side;
        constexpr bool around = Side == 3U;
        const uint entry = index / window;
        const float2 beside = float2(uint2(index % Side, index % window / Side)) - float(around);
        const auto turned = [&] {
            const uint first = entry * turns();
            const float2 start = move(first)(own);
            const bool aimed = metal::any(start != 0.0F) && metal::any(aim != 0.0F);
            const float share = aimed ? metal::precise::atan2(wedge(start, aim), metal::dot(start, aim)) / math_tau : 0.0F;
            const int next = int(metal::rint(share * float(turns())) + beside.x) + 2 * int(turns());
            const uint turn = first + uint(next) % turns();
            return Spot{turn, float2(0.0F), move(turn)(own)};
        };
        const auto stepped = [&] {
            const float2 start = move(entry)(own);
            const float2 share = shares * (aim - start);
            const float2 whole = (around ? metal::rint(share) : metal::floor(share)) + beside;
            const float2 moved = shortest * metal::select(whole, float2(0.0F), open);
            return Spot{entry, moved, start + moved};
        };
        return metal::all(open) ? turned() : stepped();
    }

    auto closest(const float2 own, const float2 local) const -> Spot {
        struct Reached {
            Spot spot;
            float distance;
        };

        const auto nearer = [&](const uint index, const Reached held) {
            const Spot next = spot<2U>(own, local, index);
            const float distance = metal::distance_squared(next.middle, local);
            return distance < held.distance ? Reached{next, distance} : held;
        };
        return fold(spots<2U>(), Reached{{0U, 0.0F, own}, INFINITY}, nearer).spot;
    }

    auto visited(const Pattern_figure figure, const Pattern_move made, const uint turn) const -> bool {
        const float2 placed = made(figure.middle);
        const float least = 0x1p-6F * metal::min(figure.half_extent.x, figure.half_extent.y);
        const auto met = [&](const uint index, const bool) {
            const float2 share = lattice.inverse * (move(index)(figure.middle) - placed);
            const float2 rest = share - metal::select(metal::rint(share), float2(0.0F), open);
            return metal::length(lattice.cell * rest) <= least;
        };
        return fold(Steps<2U * uint(plane_symmetry_turns)>(turn), false, met, [](const bool held) { return !held; });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto shortest_steps(const metal::float2x2 cell) -> metal::float2x2 {
    struct Reduced {
        metal::float2x2 steps;
        bool settled;
    };

    const auto reduced = [](const uint, const Reduced held) {
        const bool ordered = metal::length_squared(held.steps[0]) <= metal::length_squared(held.steps[1]);
        const float2 shorter = held.steps[int(!ordered)];
        const float2 longer = held.steps[int(ordered)];
        const float times = metal::rint(metal::dot(shorter, longer) / metal::length_squared(shorter));
        return Reduced{metal::float2x2(shorter, longer - times * shorter), times == 0.0F};
    };
    return fold(Steps<16U>(), Reduced{cell, false}, reduced, [](const Reduced held) { return !held.settled; }).steps;
}

static inline auto repeating(const plane_symmetry symmetry, const metal::float2x2 steps, const Pattern_period period = {}) -> Repeating_pattern {
    const bool2 open(metal::all(steps[0] == 0.0F), metal::all(steps[1] == 0.0F));
    const float2 first = !open.x ? steps[0] : !open.y ? float2(steps[1].y, -steps[1].x) : float2(1.0F, 0.0F);
    const metal::float2x2 cell(first, open.y ? float2(-first.y, first.x) : steps[1]);
    const float2 heading = metal::normalize(first);
    const metal::float2x2 upright = metal::transpose(rotation(heading));
    const float2 run = metal::abs(open.x ? heading.yx : heading);
    const bool2 closed = metal::any(open) ? !metal::all(open) && run > 1.0F - 0x1p-14F : bool2(true);
    const Repeating_lattice lattice = repeating(upright * cell, {metal::select(float2(0.0F), period.length, closed), period.stretch}, metal::precise::atan2(heading.y, heading.x));
    const metal::float2x2 shortest = metal::any(open) ? lattice.cell : shortest_steps(lattice.cell);
    return {symmetry, lattice, lattice.laid * upright, shortest, inverted(shortest), steps * float2(symmetry.glide), open};
}

#endif
