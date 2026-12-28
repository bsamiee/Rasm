#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "repeats.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_symmetry_turns = 64, shading_border_sides = 64 };

#ifdef __METAL_VERSION__
constexpr constant uint pattern_most_moves = 12U;
constexpr constant uint pattern_most_visits = 1024U;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) shading_reversing_flags : uint32_t {
    shading_reversing_flags_none = 0U,
    shading_reversing_flags_turn MEANING("Each turn") = 1U << 0U,
    shading_reversing_flags_mirror MEANING("The reflection, as in a weave of straps, which shows its other face in a mirror") = 1U << 1U,
    shading_reversing_flags_along MEANING("The first step") = 1U << 2U,
    shading_reversing_flags_up MEANING("The second step") = 1U << 3U
} shading_reversing_flags;

typedef struct SUBJECT(pattern) shading_symmetry {
    uint32_t turns PARAMETER(
        parameter_unit_one, 1, shading_symmetry_turns, "Turns about the origin that bring the pattern onto itself: 1, 2, 3, 4 or 6 where it repeats across a plane, any number in a rosette");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 where a reflection brings it onto itself too");
    float axis PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of the line it is reflected in");
    packed_float2 glide PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shares of both steps of the pattern a reflection also moves it by");
    uint32_t reversing PARAMETER(parameter_unit_one, 0, 15, "Sum of the moves that change over with under, or one color with the other: 1 a turn, 2 the reflection, 4 the first step, 8 the second");
} shading_symmetry;

// --- [BORDERS]

typedef enum __attribute__((enum_extensibility(closed))) shading_border_corner : uint32_t {
    shading_border_corner_mitered MEANING("Both runs reach the diagonal and meet there as mirror images"),
    shading_border_corner_squared MEANING("Runs stop at a square with a piece of its own"),
    shading_border_corner_round MEANING("One run bends around every corner")
} shading_border_corner;

#ifdef __METAL_VERSION__
template <int N>
struct Border_place;
#endif

typedef struct SUBJECT(pattern) shading_border {
    packed_float2 half_extent PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Half the width and height of the outer edge. An outline with equal sides takes the first, from the middle to a side")
        SUBJECT(pattern);
    float width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Breadth of the border, inward from its outer edge") SUBJECT(pattern);
    float period PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance after which its figure repeats, fitted so that every side holds whole repeats") SUBJECT(pattern);
    float radius PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Radius of the outer edge at a round corner") SUBJECT(pattern);
    uint32_t sides PARAMETER(parameter_unit_one, 0, shading_border_sides, "Sides of the outline: 4 for a rectangle, 3 or 5 and up for equal sides, fewer for a ring") SUBJECT(pattern);
    shading_border_corner corner SUBJECT(pattern);
#ifdef __METAL_VERSION__
    template <int N>
    auto operator()(const Dual_vector<2, N> at) const -> Border_place<N>;
#endif
} shading_border;

static_assert(sizeof(shading_symmetry) == 24U && alignof(shading_symmetry) == 4U);
static_assert(sizeof(shading_border) == 28U && alignof(shading_border) == 4U);

#ifdef __METAL_VERSION__

struct Pattern_copy {
    metal::float2x2 axes MEANING("Takes a length of the figure to the tile");
    metal::float2x2 inverse MEANING("Takes a length on the tile to the figure");
    float2 origin MEANING("Where the origin of the figure lies on the tile");
    int2 step MEANING("Steps away from the first copy, the same one tile on");
    uint turn MEANING("Turns made, a mirrored copy counting on past the last");
    uint holder MEANING("Draw of the copy it lies inside, 0 for none");
    float mirrored MEANING("-1 where the figure is turned over, 1 elsewhere");
    float reversed MEANING("-1 where its over lies under and its two colors change places, 1 elsewhere");

    auto key(const uint figure, const uint field) const -> uint4 { return pcg(uint4(as_type<uint2>(step), metal::insert_bits(turn, figure, 8U, 24U), field + holder)); }

    auto placed(const float2 own) const -> float2 { return origin + axes * own; }

    auto placed(const Pattern_copy inner) const -> Pattern_copy {
        return {axes * inner.axes, inner.inverse * inverse, placed(inner.origin), inner.step, inner.turn, key(0U, inner.holder).x, mirrored * inner.mirrored, reversed * inner.reversed};
    }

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
};

struct Pattern_cell {
    Pattern_copy own;
    Pattern_copy beside MEANING("Copy across the nearest wall, its own where it has none");
    float2 middle MEANING("Middle of the cell on the tile");
    float2 wall MEANING("Direction out through that wall");
    float reach MEANING("From the middle to the wall, infinite where there is none");

    template <typename Point>
    [[gnu::always_inline]] auto distance(const Point& at) const {
        using metal::dot;
        return reach - dot(at - middle, wall);
    }
};

struct Pattern_figure {
    float2 middle;
    float2 half_extent;
    uint turns MEANING("Turns before one brings its middle onto another copy");
    uint moves MEANING("Copies in one repeat, mirrored ones after turned ones");
    bool piece MEANING("Copies on one middle are one and the same, as tiles that never overlap");
};

struct Pattern_move {
    metal::float2x2 axes;
    float2 shift;
    uint turn;

    auto operator()(const float2 own) const -> float2 { return axes * own + shift; }
};

struct Repeating_pattern {
    shading_symmetry symmetry;
    Repeating_lattice lattice;
    metal::float2x2 steps MEANING("Its two steps in the frame it is stated in, where every search runs");
    metal::float2x2 shortest MEANING("Two shortest steps between the same places");
    metal::float2x2 shares MEANING("Takes a place to the times each of those is taken");
    metal::array<int2, 2> taken MEANING("Stated steps in each of those");
    metal::float2x2 spin MEANING("One turn");
    metal::float2x2 mirror;
    float2 glide;
    bool2 open MEANING("Directions it never repeats in");
    bool2 missing MEANING("Steps the pattern states none of. A rosette states neither, and a tile that repeats takes their place");

    // --- [MOVES]

    auto turns() const -> uint { return metal::max(symmetry.turns, 1U); }

    auto rosette() const -> bool { return metal::all(missing); }

    auto stated() const -> Pattern_move { return {metal::float2x2(1.0F), float2(0.0F), 0U}; }

    auto reflected() const -> Pattern_move { return {mirror, glide, turns()}; }

    auto move(const uint turn) const -> Pattern_move {
        const uint around = turn % turns();
        const float share = 2.0F * float(around) / float(turns());
        const metal::float2x2 turned = around > 0U ? rotation(float2(metal::cospi(share), metal::sinpi(share))) : metal::float2x2(1.0F);
        return turn < turns() ? Pattern_move{turned, float2(0.0F), turn} : Pattern_move{turned * mirror, turned * glide, turn};
    }

    auto copy(const Pattern_move made, const int2 step) const -> Pattern_copy {
        const uint4 reversing = uint4(made.turn % turns(), uint(made.turn >= turns()), as_type<uint2>(step)) & (uint4(symmetry.reversing) >> uint4(0U, 1U, 2U, 3U));
        return {
            lattice.laid * made.axes,
            metal::transpose(made.axes) * lattice.stated,
            lattice.cell * float2(step) + lattice.laid * made.shift,
            lattice.wrapped(step),
            made.turn,
            0U,
            made.turn < turns() ? 1.0F : -1.0F,
            ((reversing.x ^ reversing.y ^ reversing.z ^ reversing.w) & 1U) != 0U ? -1.0F : 1.0F
        };
    }

    // --- [FIGURES]

    auto figure(const float2 middle, const float2 half_extent = 0.0F, const bool piece = true) const -> Pattern_figure {
        struct Orbit {
            Pattern_move made;
            bool met;
        };

        const float least = metal::max(0x1p-6F * metal::min(half_extent.x, half_extent.y), 0x1p-10F * metal::length(rosette() ? middle : shortest[0]));
        const auto meets = [&](const float2 place, const float2 other) { return metal::length(place - other - shortest * rounded(place - other)) <= least; };
        const auto until = [&](const float2 other, const bool met, const uint most) {
            const auto turned = [&](const uint, const Orbit held) {
                const Pattern_move next = followed(held.made);
                return Orbit{next, meets(next(middle), other)};
            };
            return fold(Steps<pattern_most_moves>(most), Orbit{stated(), met}, turned, [](const Orbit held) { return !held.met; });
        };
        const float2 reflection = reflected()(middle);
        const uint own = rosette() ? meets(spin * middle, middle) ? 1U : turns() : until(middle, false, turns()).made.turn;
        const auto shared = [&] { return rosette() ? meets(move(sector(middle, reflection))(middle), reflection) : until(reflection, meets(middle, reflection), own - 1U).met; };
        return {middle, half_extent, own, own << uint(symmetry.mirrored != 0U && !shared()), piece};
    }

    // --- [CELLS]

    auto nearest(const Pattern_figure figure, const float2 point) const -> Pattern_copy {
        const Home at = home(point);
        return lifted(at, closest(figure, at.own));
    }

    auto nearest(const float2 middle, const float2 point) const -> Pattern_copy { return nearest(figure(middle), point); }

    [[gnu::always_inline]] auto cell(const Pattern_figure figure, const float2 point) const -> Pattern_cell {
        const Home at = home(point);
        const Spot own = closest(figure, at.own);
        const Wall wall = walled(figure, at.own, own);
        return {lifted(at, own), lifted(at, wall.spot), lattice.cell * float2(at.site) + lattice.laid * own.middle, wall.facing, wall.reach};
    }

    [[gnu::always_inline]] auto cell(const float2 middle, const float2 point) const -> Pattern_cell { return cell(figure(middle), point); }

    // --- [COPIES]

    template <typename T, typename Visit>
    [[gnu::always_inline]] auto copies(const Pattern_figure figure, const float2 point, const float reach, const T start, const Visit visit) const -> T {
        struct Row {
            Pattern_move made;
            uint next;
            uint moves;
            int row;
            int last;
            int first;
            uint count;

            auto pending() const -> bool { return row < last || next < moves; }
        };

        const Home at = home(point);
        const uint around = figure.piece ? figure.turns : turns();
        const uint moves = figure.piece ? figure.moves : turns() << uint(symmetry.mirrored != 0U);
        const float2 along = shortest[0];
        const float2 up = shortest[1];
        const float area = wedge(along, up);
        const float2 room = reach * metal::sqrt(lattice.stated[0] * lattice.stated[0] + lattice.stated[1] * lattice.stated[1]);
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
            const Pattern_move made = further ? held.made : held.next == 0U ? stated() : following(around, held.made);
            const float2 half_extent = metal::abs(made.axes[0]) * figure.half_extent.x + metal::abs(made.axes[1]) * figure.half_extent.y + room;
            const float2 offset = at.own - made(figure.middle);
            const float middle = wedge(along, offset) / area;
            const float spread = metal::dot(metal::abs(along.yx), half_extent) / metal::abs(area);
            const float2 rows = whole(float2(middle - spread, middle + spread), open.y);
            const int row = further ? held.row + 1 : int(rows.x);
            const bool met = further || rows.x <= rows.y;
            const float2 from = offset - float(row) * up;
            const float2 across = span(from.x, along.x, half_extent.x);
            const float2 above = span(from.y, along.y, half_extent.y);
            const float2 columns = whole(float2(metal::max(across.x, above.x), metal::min(across.y, above.y)), open.x);
            return Row{made, held.next + uint(!further), held.moves, row, met ? int(rows.y) : row, int(columns.x), met ? Steps<pattern_most_visits>(columns.y - columns.x + 1.0F).count : 0U};
        };
        const auto stepped = [&](const Row held, const uint item, const T state)
                                 __attribute__((always_inline)) { return visit(state, copy(held.made, at.site + counted(float2(float(held.first + int(item)), float(held.row))))); };
        return fold_sources(Steps<pattern_most_visits>(), Row{stated(), 0U, moves, 0, 0, 0, 0U}, start, entered, stepped);
    }

private:
    struct Home {
        int2 site;
        float2 own;
    };

    struct Spot {
        uint turn;
        float2 times;
        float2 middle;
    };

    struct Wall {
        Spot spot;
        float2 facing;
        float reach;
        float distance;
    };

    auto followed(const Pattern_move made) const -> Pattern_move { return {spin * made.axes, spin * made.shift, made.turn + 1U}; }

    auto following(const uint around, const Pattern_move made) const -> Pattern_move { return made.turn + 1U == around ? reflected() : followed(made); }

    auto rounded(const float2 apart) const -> float2 { return metal::select(metal::rint(shares * apart), float2(0.0F), open); }

    auto counted(const float2 times) const -> int2 { return taken[0] * int(times.x) + taken[1] * int(times.y); }

    auto sector(const float2 start, const float2 aim) const -> uint {
        const bool aimed = metal::any(start != 0.0F) && metal::any(aim != 0.0F);
        const float share = aimed ? metal::precise::atan2(wedge(start, aim), metal::dot(start, aim)) / math_tau : 0.0F;
        return uint(int(metal::rint(share * float(turns()))) + int(turns())) % turns();
    }

    auto home(const float2 point) const -> Home {
        const int2 site = int2(metal::select(metal::rint(lattice.inverse * point), float2(0.0F), open));
        return {site, lattice.stated * (point - lattice.cell * float2(site))};
    }

    auto lifted(const Home at, const Spot spot) const -> Pattern_copy { return copy(move(spot.turn), at.site + counted(spot.times)); }

    auto closest(const Pattern_figure figure, const float2 own) const -> Spot {
        struct Reached {
            Pattern_move made;
            Spot spot;
            float distance;
        };

        const auto nearer = [&](const Reached held, const uint turn, const float2 times, const float2 middle) {
            const float distance = metal::distance_squared(middle, own);
            return distance < held.distance ? Reached{held.made, {turn, times, middle}, distance} : held;
        };
        const auto stepped = [&](const uint, const Reached held) {
            const float2 start = held.made(figure.middle);
            const float2 low = metal::select(metal::floor(shares * (own - start)), float2(0.0F), open);
            const Reached best = fold(Steps<4U>(), held, [&](const uint corner, const Reached kept) {
                const float2 times = low + metal::select(float2(uint2(corner & 1U, corner >> 1U)), float2(0.0F), open);
                return nearer(kept, held.made.turn, times, start + shortest * times);
            });
            return with<&Reached::made>(best, following(figure.turns, held.made));
        };
        const auto turned = [&](const uint, const Reached held) {
            const uint turn = held.made.turn + sector(held.made(figure.middle), own) % figure.turns;
            return with<&Reached::made>(nearer(held, turn, float2(0.0F), move(turn)(figure.middle)), reflected());
        };
        const Reached start{stated(), {0U, float2(0.0F), figure.middle}, INFINITY};
        return rosette() ? fold(Steps<2U>(figure.moves / figure.turns), start, turned).spot : fold(Steps<pattern_most_moves>(figure.moves), start, stepped).spot;
    }

    auto walled(const Pattern_figure figure, const float2 point, const Spot own) const -> Wall {
        struct Around {
            Pattern_move made;
            Wall wall;
        };

        const auto met = [&](const uint turn, const float2 times, const float2 middle, const Wall held) {
            const float2 apart = middle - own.middle;
            const float2 facing = apart * lattice.stated;
            const float steepness = metal::length(facing);
            const float reach = 0.5F * metal::length_squared(apart);
            const float distance = (reach - metal::dot(apart, point - own.middle)) / steepness;
            return distance < held.distance ? Wall{{turn, times, middle}, facing / steepness, reach / steepness, distance} : held;
        };
        const float diagonal = metal::dot(shortest[0], shortest[1]) > 0.0F ? -1.0F : 1.0F;
        const auto stepped = [&](const uint index, const Wall held) {
            const float2 way = index == 0U ? float2(1.0F, 0.0F) : index == 1U ? float2(0.0F, 1.0F) : float2(1.0F, diagonal);
            const float2 times = metal::dot(shortest * way, point - own.middle) < 0.0F ? -way : way;
            return metal::any(open && way != 0.0F) ? held : met(own.turn, own.times + times, own.middle + shortest * times, held);
        };
        const auto turned = [&](const uint, const Around held) {
            const float2 begun = held.made(figure.middle);
            const float2 near = rounded(own.middle - begun);
            const auto beside = [&](const uint index, const Wall kept) {
                const float2 way = float2(uint2(index % 3U, index / 3U)) - 1.0F;
                const float2 times = near + way;
                return metal::any(open && way != 0.0F) ? kept : met(held.made.turn, times, begun + shortest * times, kept);
            };
            return Around{following(figure.turns, held.made), held.made.turn == own.turn ? held.wall : fold(Steps<9U>(), held.wall, beside)};
        };
        const auto swept = [&](const uint index, const Wall held) {
            const Pattern_move made = index < 3U ? stated() : reflected();
            const uint past = index % 3U;
            const uint turn = made.turn + (sector(made(figure.middle), own.middle) + (past < 2U ? past : turns() - 1U)) % turns();
            return past < turns() && turn != own.turn ? met(turn, float2(0.0F), move(turn)(figure.middle), held) : held;
        };
        const Wall start{own, float2(0.0F), INFINITY, INFINITY};
        const auto sectors = [&] { return fold(Steps<6U>(figure.turns > 1U || figure.moves > 1U ? 3U * (figure.moves / figure.turns) : 0U), start, swept); };
        const auto lattices = [&] { return fold(Steps<pattern_most_moves>(figure.moves), Around{stated(), fold(Steps<3U>(), start, stepped)}, turned).wall; };
        return rosette() ? sectors() : lattices();
    }
};

// --- [BORDERS]

template <int N>
struct Border_place {
    Dual<N> along MEANING("Repeats along the run from the nearest corner, from its start in a run without corners");
    Dual<N> across MEANING("Share of the breadth, 0 at the outer edge and 1 at the inner");
    float mirrored MEANING("-1 on the half of a side whose figure is a mirror image, 1 elsewhere");
    float fold MEANING("Distance to the nearest line a figure is mirrored in, infinite where none is");
    uint side;
    int repeat MEANING("Number of the repeat, counted counterclockwise from the start of its side");
    bool corner MEANING("In the square of a corner, whose own place runs from 0 to 1 along both sides");

    auto inside() const -> bool { return across.value >= 0.0F && across.value <= 1.0F; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PATTERNS]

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

[[gnu::always_inline]] static inline auto repeating(const shading_symmetry symmetry, const metal::float2x2 steps, const Pattern_period period = {}, const float angle = 0.0F) -> Repeating_pattern {
    const metal::float2x2 frame = rotation(angle);
    const metal::float2x2 upright = metal::transpose(frame);
    const bool2 missing(metal::all(steps[0] == 0.0F), metal::all(steps[1] == 0.0F));
    const bool single = metal::all(missing);
    const float2 beside = metal::abs(frame * steps[int(missing.x)]);
    const bool2 level(single || beside.y > beside.x, !single && beside.y > beside.x);
    const float2 side = metal::select(period.length.yy, period.length.xx, level);
    const bool2 open = missing && !(side > 0.0F);
    const auto filled = [&](const int axis) {
        const float2 other = steps[1 - axis];
        const float2 square = single ? float2(uint2(axis == 0, axis == 1)) : (axis == 1 ? 1.0F : -1.0F) * float2(-other.y, other.x);
        const float2 across = upright * (level[axis] ? float2(side[axis], 0.0F) : float2(0.0F, side[axis]));
        return !missing[axis] ? steps[axis] : open[axis] ? square : across;
    };
    const metal::float2x2 cell(filled(0), filled(1));
    const float2 run = metal::abs(metal::normalize(frame * cell[int(open.x)]));
    const bool2 closed = metal::any(open) ? bool2(!metal::all(open)) && run > 1.0F - 0x1p-14F : bool2(true);
    const uint reversing = symmetry.reversing & ~(missing.x ? uint(shading_reversing_flags_along) : 0U) & ~(missing.y ? uint(shading_reversing_flags_up) : 0U);
    const bool2 flipped((reversing & shading_reversing_flags_along) != 0U, (reversing & shading_reversing_flags_up) != 0U);
    const bool both = metal::all(flipped);
    const int2 across(flipped.x && !both ? 2 : 1, int(both));
    const int2 down(int(both), both ? -1 : flipped.y ? 2 : 1);
    const auto kept = metal::float2x2(float2(across), float2(down));
    const Repeating_lattice fitted = repeating(cell * kept, Pattern_period(metal::select(float2(0.0F), period.length, closed), period.stretch), angle);
    const auto counted = [&](const int2 times) { return across * times.x + down * times.y; };
    const auto lattice = with<&Repeating_lattice::cell, &Repeating_lattice::inverse, &Repeating_lattice::steps>(
        fitted, fitted.cell * inverted(kept), kept * fitted.inverse, metal::array<int2, 2>{{counted(fitted.steps[0]), counted(fitted.steps[1])}});
    const metal::float2x2 shortest = metal::any(open) ? cell : shortest_steps(cell);
    const metal::float2x2 taken = inverted(cell) * shortest;
    const float turn = 2.0F / float(metal::max(symmetry.turns, 1U));
    const float reflected = 2.0F * M_1_PI_F * symmetry.axis;
    const float2 line(metal::cospi(reflected), metal::sinpi(reflected));
    return {
        with<&shading_symmetry::reversing>(symmetry, reversing),
        lattice,
        cell,
        shortest,
        inverted(shortest),
        {{int2(metal::rint(taken[0])), int2(metal::rint(taken[1]))}},
        rotation(float2(metal::cospi(turn), metal::sinpi(turn))),
        metal::float2x2(line, float2(line.y, -line.x)),
        steps * float2(symmetry.glide),
        open,
        missing
    };
}

// --- [BORDERS]

template <int N>
[[gnu::always_inline]] inline auto shading_border::operator()(const Dual_vector<2, N> at) const -> Border_place<N> {
    struct Side {
        Dual<N> depth;
        Dual<N> tangent;
        float length;
        float lean;
        uint number;
    };

    const float2 half_size(half_extent);
    const float2 place = at.value();
    const auto whole = [&](const float length) { return metal::max(Lattice_repeat::fitted(float2(length, 0.0F), float2(period)).count.x, 1.0F); };
    const auto boxed = [&] {
        const bool level = half_size.y - metal::abs(place.y) < half_size.x - metal::abs(place.x);
        const int lane = int(level);
        const float outward = place[lane] < 0.0F ? -1.0F : 1.0F;
        return Side{half_size[lane] - at[lane] * outward, at[1 - lane] * (level ? -outward : outward), 2.0F * half_size[1 - lane], 1.0F, uint(level) + 2U * uint(outward < 0.0F)};
    };
    const auto equal = [&] {
        const float share = float(sides) / math_tau;
        const float number = metal::rint(metal::any(place != 0.0F) ? metal::precise::atan2(place.y, place.x) * share : 0.0F);
        const float2 heading = bearing(number / share);
        const float lean = metal::tan(M_PI_F / float(sides));
        return Side{half_size.x - dot(at, heading), dot(at, float2(-heading.y, heading.x)), 2.0F * half_size.x * lean, lean, uint(int(number) + int(sides)) % sides};
    };
    const auto cornered = [&](const Side side) {
        const bool squared = corner == shading_border_corner_squared;
        const float reach = width * side.lean;
        const float run = side.length - 2.0F * reach;
        const Dual<N> passed = 0.5F * side.length - abs(side.tangent);
        const float count = whole(squared ? run : side.length);
        const float pace = run > 0.0F ? (squared ? count : count - 2.0F * safe_div(reach, period)) / run : safe_div(1.0F, period);
        const bool near = passed.value < reach;
        const Dual<N> along = near ? (squared ? passed / reach : passed * safe_div(1.0F, period)) : (passed - reach) * pace + (squared ? 0.0F : safe_div(reach, period));
        const bool past = side.tangent.value > 0.0F;
        const float middle = metal::abs(side.tangent.value);
        const float diagonal = metal::abs(passed.value - side.depth.value * side.lean) * metal::rsqrt(1.0F + side.lean * side.lean);
        return Border_place<N>{
            along,
            side.depth / width,
            past ? -1.0F : 1.0F,
            squared ? (near ? INFINITY : metal::min(middle, passed.value - reach)) : metal::min(middle, diagonal),
            side.number,
            int(metal::floor(past ? count - along.value : along.value)),
            squared && near
        };
    };
    const auto ringed = [&] {
        const float count = whole(math_tau * (half_size.x - 0.5F * width));
        const Dual<N> along = metal::any(place != 0.0F) ? turn(at[0], at[1]) * count : Dual<N>(0.0F);
        return Border_place<N>{along, (half_size.x - length(at)) / width, 1.0F, INFINITY, 0U, int(metal::floor(along.value)), false};
    };
    const auto rounded = [&](const Side side) {
        const float reach = metal::clamp(radius, 0.0F, metal::min(half_size.x, half_size.y));
        const float quarter = half_size.x + half_size.y + (M_PI_2_F - 2.0F) * reach;
        const Dual<N> past = abs(side.tangent) - (0.5F * side.length - reach);
        const Dual<N> inner = reach - side.depth;
        const bool bent = past.value > 0.0F;
        const Dual<N> run = side.length * 0.5F - reach + (bent ? turn(inner, past) * (math_tau * reach) : past);
        const float start = float(side.number) * quarter + half_size.y + (M_PI_4_F - 1.0F) * reach;
        const Dual<N> along = (start + (side.tangent.value < 0.0F ? -run : run)) * (0.25F * whole(4.0F * quarter) / quarter);
        return Border_place<N>{along, (bent ? reach - length(inner, past) : side.depth) / width, 1.0F, INFINITY, 0U, int(metal::floor(along.value)), false};
    };
    return sides < 3U ? ringed() : sides == 4U ? (corner == shading_border_corner_round ? rounded(boxed()) : cornered(boxed())) : cornered(equal());
}

#endif
