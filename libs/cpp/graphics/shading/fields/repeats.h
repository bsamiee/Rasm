#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shading_pattern_steps {
    packed_float2 along MEANING("Step in meters after which the pattern comes round again, in its own upright frame, 0 where nothing repeats");
    packed_float2 up MEANING("Such a step in another direction, 0 for lines that stand one step apart and never end");
    float angle MEANING("Radians its frame is turned from right and down");
} shading_pattern_steps;

typedef struct shading_pattern_reach {
    float along MEANING("Times the first step is taken from one edge of a tile to the opposite one");
    float up MEANING("Times the second is");
    float x MEANING("Meters to the right in the pattern as stated for each meter from edge to edge");
    float y MEANING("Meters down in it");
} shading_pattern_reach;

typedef enum __attribute__((flag_enum)) shading_pattern_side_flags : uint32_t {
    shading_pattern_side_flags_across MEANING("Left meets right") = 1U << 0U,
    shading_pattern_side_flags_down MEANING("Top meets bottom") = 1U << 1U
} shading_pattern_side_flags;

typedef struct shading_pattern_fit {
    shading_pattern_reach across;
    shading_pattern_reach down;
    float change MEANING("Largest share a distance between its lines changes by. A lean counts 4 times its tangent, so 1 degree weighs as much as 7%");
    uint32_t closes MEANING("shading_pattern_side_flags of the sides the pattern comes round on");
} shading_pattern_fit;

typedef struct shading_pattern_turned {
    packed_float2 along;
    packed_float2 up;
    float cosine;
    float sine;
} shading_pattern_turned;

static_assert(sizeof(shading_pattern_steps) == 20U && alignof(shading_pattern_steps) == 4U);
static_assert(sizeof(shading_pattern_reach) == 16U && sizeof(shading_pattern_fit) == 40U && sizeof(shading_pattern_turned) == 24U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COUNTS]

MEANING("Whole number whose share of a length lies nearest the length over times") static inline float shading_pattern_repeat_count(const float times) {
    const float whole = SCALAR(floor)(times);
    const float count = (times - whole) * (2.0F * whole + 1.0F) > whole ? whole + 1.0F : whole;
    return count < 16777216.0F ? count : 16777216.0F;
}

MEANING("Largest change that still closes a pattern for an author who allows a stretch. At 1 every pattern closes") static inline float shading_pattern_most_change(const float stretch) {
    return stretch < 1.0F ? stretch + 1.0F / 16384.0F : 1.0e30F;
}

// --- [FITTING]

static inline shading_pattern_turned shading_pattern_steps_turned(const shading_pattern_steps steps, const float cosine, const float sine) {
    const shading_pattern_turned turned = {
        {cosine * steps.along.x - sine * steps.along.y, sine * steps.along.x + cosine * steps.along.y}, {cosine * steps.up.x - sine * steps.up.y, sine * steps.up.x + cosine * steps.up.y}, cosine, sine
    };
    return turned;
}

static inline bool shading_pattern_is_crossed(const shading_pattern_turned lines) { return lines.up.x * lines.up.x + lines.up.y * lines.up.y > 0.0F; }

static inline shading_pattern_reach shading_pattern_reached(const shading_pattern_turned lines, const float width, const float height, const float along, const float up) {
    const float square = lines.along.x * lines.along.x + lines.along.y * lines.along.y;
    const float met = width * lines.along.x + height * lines.along.y;
    const bool passes = along * along > 0.0F;
    const float scale = passes ? along * square / met : 1.0F;
    const float slack = passes ? 0.0F : -met / square;
    const bool crossed = shading_pattern_is_crossed(lines);
    const float x = crossed ? along * lines.along.x + up * lines.up.x : width * scale + slack * lines.along.x;
    const float y = crossed ? along * lines.along.y + up * lines.up.y : height * scale + slack * lines.along.y;
    const shading_pattern_reach reached = {along, up, x / (width + height), y / (width + height)};
    return reached;
}

static inline float shading_pattern_line_change(const float ahead, const float aside) {
    const float spacing = __builtin_fabsf(1.0F / __builtin_sqrtf(ahead * ahead + aside * aside) - 1.0F);
    const float lean = 4.0F * __builtin_fabsf(aside) / ahead;
    return ahead <= 0.0F ? __FLT_MAX__ : lean > spacing ? lean : spacing;
}

static inline shading_pattern_fit shading_pattern_joined(
    const shading_pattern_fit held, const shading_pattern_turned lines, const shading_pattern_reach across, const shading_pattern_reach down, const uint32_t closes) {
    const float cosine = lines.cosine;
    const float sine = lines.sine;
    const packed_float2 own = {cosine * across.x + sine * across.y, cosine * down.x + sine * down.y};
    const packed_float2 other = {cosine * across.y - sine * across.x, cosine * down.y - sine * down.x};
    const float apart = shading_pattern_line_change(cosine * own.x + sine * own.y, cosine * own.y - sine * own.x);
    const float over = shading_pattern_is_crossed(lines) ? shading_pattern_line_change(cosine * other.y - sine * other.x, cosine * other.x + sine * other.y) : 0.0F;
    const shading_pattern_fit fit = {across, down, across.x * down.y <= across.y * down.x ? __FLT_MAX__ : apart > over ? apart : over, closes};
    return fit.change < held.change ? fit : held;
}

static inline shading_pattern_reach shading_pattern_step(
    const shading_pattern_turned lines, const float width, const float height, const float x, const float y, const bool level, const int32_t beside, const int32_t beyond) {
    const bool crossed = shading_pattern_is_crossed(lines);
    const float up = crossed ? __builtin_rintf((lines.along.x * y - lines.along.y * x) / (lines.along.x * lines.up.y - lines.along.y * lines.up.x)) + STATIC_CAST(float, beside) : 0.0F;
    const float across = lines.along.x * (crossed && !level ? 16.0F : 1.0F);
    const float down = lines.along.y * (crossed && level ? 16.0F : 1.0F);
    const float column = __builtin_floorf(((x - up * lines.up.x) * across + (y - up * lines.up.y) * down) / (lines.along.x * across + lines.along.y * down));
    const bool along = crossed || width * lines.along.x + height * lines.along.y != 0.0F;
    return shading_pattern_reached(lines, width, height, along ? column + STATIC_CAST(float, beyond) : 0.0F, up);
}

MEANING("Nearest pattern that comes round on the sides of a tile, or on one of them, within the change its author allows. A side of 0 stays open") static inline shading_pattern_fit
shading_pattern_fitted(const shading_pattern_turned lines, const float width, const float height, const float stretch) {
    const float most = shading_pattern_most_change(stretch);
    const bool repeats = lines.along.x * lines.along.x + lines.along.y * lines.along.y > 0.0F;
    const shading_pattern_fit open = {{0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}, 0.0F, 0U};
    shading_pattern_fit fit = open;
    fit.change = __FLT_MAX__;
    const int32_t start = shading_pattern_is_crossed(lines) ? 0 : 6;
    for (int32_t first = start; first < 8 && repeats && width > 0.0F && height > 0.0F; first++) {
        const shading_pattern_reach down = shading_pattern_step(lines, 0.0F, height, 0.0F, height, false, first / 2 - 1, first % 2);
        for (int32_t second = start; second < 10; second++) {
            const bool square = second >= 8;
            const shading_pattern_reach across =
                shading_pattern_step(lines, width, 0.0F, square ? width * down.y : width, square ? -width * down.x : 0.0F, true, square ? 0 : second / 2 - 1, second % 2);
            fit = shading_pattern_joined(fit, lines, across, down, shading_pattern_side_flags_across | shading_pattern_side_flags_down);
        }
    }
    for (int32_t side = 0; side < 2; side++) {
        const bool level = side == 0;
        const float wide = level ? width : 0.0F;
        const float high = level ? 0.0F : height;
        const bool sought = repeats && wide + high > 0.0F && fit.change > most;
        for (int32_t trial = start; trial < 8 && sought; trial++) {
            const shading_pattern_reach reach = shading_pattern_step(lines, wide, high, wide, high, level, trial / 2 - 1, trial % 2);
            const shading_pattern_reach turned = {0.0F, 0.0F, level ? -reach.y : reach.y, level ? reach.x : -reach.x};
            const uint32_t flag = level ? shading_pattern_side_flags_across : shading_pattern_side_flags_down;
            const shading_pattern_fit straight = shading_pattern_joined(fit, lines, level ? reach : open.across, level ? open.down : reach, flag);
            fit = shading_pattern_joined(straight, lines, level ? reach : turned, level ? turned : reach, flag);
        }
    }
    return fit.change > most ? open : fit;
}

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Pattern_period {
    float2 length;
    float stretch;

    Pattern_period(const float2 span = 0.0F, const float most = 1.0F)
        : length(span), stretch(most) {}

    MEANING("What of it a pattern drawn at a place closes: the tile that place lies on, in its own frame, and nothing on a piece, which ends at its edges") auto on(const Surface_location& at) const
        -> Pattern_period {
        return {metal::any(length > 0.0F) ? at.period().xy : length, stretch};
    }
};

struct Lattice_repeat {
    float2 count;
    float2 pitch;

    static auto fitted(const Pattern_period period, const float2 pitch, const float2 unit = float2(1.0F)) -> Lattice_repeat {
        const float2 module = pitch * unit;
        const float2 times = metal::select(float2(0.0F), safe_div(period.length, module), period.length > 0.0F && module > 0.0F);
        const float2 nearest(shading_pattern_repeat_count(times.x), shading_pattern_repeat_count(times.y));
        const bool2 closes = metal::abs(times / metal::max(nearest, 1.0F) - 1.0F) <= shading_pattern_most_change(period.stretch);
        const float2 count = unit * metal::select(float2(0.0F), nearest, closes);
        return {count, metal::select(pitch, period.length / metal::max(count, 1.0F), count > 0.0F)};
    }

    auto wrapped(const float2 index) const -> float2 { return metal::select(index, index - count * metal::floor((index + 0.5F) / metal::max(count, 1.0F)), count > 0.0F); }

    auto key(const float2 index, const uint field, const uint stream) const -> uint4 { return pcg(uint4(as_type<uint2>(int2(wrapped(index))), field, stream)); }
};

struct Repeating_lattice {
    metal::float2x2 cell MEANING("Its two steps on the tile");
    metal::float2x2 inverse MEANING("Takes a place on the tile to the times each step is taken");
    metal::float2x2 stated MEANING("Takes a place on the tile to its place in the frame of the pattern as stated");
    metal::float2x2 laid MEANING("Takes a place in that frame to the tile");
    float2 period MEANING("Lengths of the sides it closes, 0 for an open one");
    metal::array<int2, 2> steps MEANING("Times each step is taken from edge to edge, across and down");

    template <typename Product>
    static auto homeward(const int2 site, const int2 across, const int2 down) -> int2 {
        const auto crossed = [](const int2 a, const int2 b) { return Product(a.x) * Product(b.y) - Product(a.y) * Product(b.x); };
        const auto dotted = [](const int2 a, const int2 b) { return Product(a.x) * Product(b.x) + Product(a.y) * Product(b.y); };
        const int2 first = metal::any(across != 0) ? across : int2(down.y, -down.x);
        const int2 second = metal::any(down != 0) ? down : int2(-across.y, across.x);
        const Product area = crossed(first, second);
        const auto turns = [](const Product share, const Product whole) { return int(share / whole) - int(share % whole != 0 && (share < 0) != (whole < 0)); };
        const auto rowed = [&] {
            const int2 row = site - down * turns(crossed(first, site), area);
            return row - across * turns(dotted(row, first), dotted(first, first));
        };
        return area != 0 ? rowed() : site;
    }

    auto wrapped(const int2 site, const int halvings = 0) const -> int2 {
        const int cells = 1 << halvings;
        const int2 across = steps[0] * cells;
        const int2 down = steps[1] * cells;
        const int2 widest = metal::max3(metal::abs(site), metal::abs(across), metal::abs(down));
        return metal::max(widest.x, widest.y) < (1 << 15) ? homeward<int>(site, across, down) : homeward<long>(site, across, down);
    }

    auto count(const int axis) const -> int;

    MEANING("Rows of its first step that differ before the tile comes round, 0 where they never do") auto rows() const -> int { return count(1); }

    MEANING("Times its first step is taken before the tile comes round, for lines one step apart the lines that differ") auto columns() const -> int { return count(0); }

    auto cells() const -> int2 {
        const int2 across = metal::abs(steps[0]);
        const int2 down = metal::abs(steps[1]);
        return metal::all(metal::min(across, down) == 0) ? across + down : int2(0);
    }

    auto homed(const float2 own) const -> float2 { return own - stated * (period * metal::floor(safe_div(laid * own, period) + 0x1p-14F)); }
};

struct Lattice_tiling {
    metal::float2x2 laid MEANING("Takes a place counted in cells to one where whole cells lie from edge to edge of the tile");
    int2 period MEANING("Cells after which the first axis and the second come round, 0 for never");
    int slant MEANING("Cells the first axis has moved over each time the second comes round");
};

struct Strand_guide {
    Dual<2> along;
    Dual<2> across;
    bool closed;
    float stretch MEANING("Most a regular spacing along it or across may change by to close that tile") = 1.0F;
    metal::float2x2 tile MEANING("Change of along and across from edge to edge of a repeating tile, to the right and down, 0 for a side that is open") = metal::float2x2(0.0F);

    auto repeats() const -> bool2 { return bool2(metal::any(tile[0] != 0.0F), metal::any(tile[1] != 0.0F)); }

    auto fitted(metal::float2x2 steps) const -> Repeating_lattice;

    [[gnu::always_inline]] auto steered(const Dual<2> offset) const -> Strand_guide { return with<&Strand_guide::across>(*this, across + offset); }

    auto metric() const -> metal::float2x2 { return {along.slope * (closed ? math_tau * across.value : 1.0F), across.slope}; }

    auto location() const -> Surface_location {
        const Dual_vector<2, 2> point = closed ? bearing_pi(2.0F * along) * across : Dual_vector<2, 2>{{{along, across}}};
        return Surface_location::of({{{point[0], point[1], Dual<2>()}}}, 1.0F, {{float3(closed ? float2(0.0F) : tile[0], 0.0F), float3(closed ? float2(0.0F) : tile[1], 0.0F)}});
    }

    auto footprint() const -> Dual_vector<2, 2> {
        const auto tangent = gradient(along.without_unresolved_variance());
        const auto x = closed ? tangent * (math_tau * across.without_unresolved_variance()) : tangent;
        const auto y = gradient(across.without_unresolved_variance());
        const Dual<2> a = length_squared(x);
        const Dual<2> b = length_squared(y);
        const Dual<2> major = sqrt(0.5F * (a + b + length(a - b, 2.0F * dot(x, y))));
        return {{{major, safe_div(abs(x[0] * y[1] - x[1] * y[0]), major)}}};
    }
};

struct Repeating_guide {
    Strand_guide path;
    float2 step MEANING("Meters along and across it after which its pattern comes round, as the tile took them");
    int rows MEANING("Steps across that differ before the tile comes round, 0 where they never do");

    auto row(float index) const -> int;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TILING]

MEANING("Steps between copies of one thing on a tile: the pitch stated as the tile takes it, or the tile itself where none is, 0 on a side that never repeats") static inline auto copy_steps(
    const Pattern_period period, const float2 pitch) -> float2 {
    return metal::select(period.length, Lattice_repeat::fitted(period, pitch).pitch, pitch > 0.0F);
}

MEANING("Steps of upright rows and columns, or of either alone where the other distance is 0") static inline auto grid_steps(const float2 pitch, const float angle = 0.0F) -> shading_pattern_steps {
    const bool crossed = pitch.x > 0.0F;
    return {crossed ? float2(pitch.x, 0.0F) : float2(0.0F, pitch.y), crossed ? float2(0.0F, pitch.y) : float2(0.0F), angle};
}

MEANING("Number of a repeat of so many that stands for the one given, itself where nothing repeats") static inline auto wrapped_index(const int index, const int count) -> int {
    const int left = count > 0 ? index % count : index;
    return left < 0 && count > 0 ? left + count : left;
}

static inline auto shared_step(const uint2 steps) -> uint {
    return fold(Steps<40U>(), steps, [](const uint, const uint2 pair) { return uint2(pair.y, pair.x % pair.y); }, [](const uint2 pair) { return pair.y > 0U; }).x;
}

inline auto Repeating_lattice::count(const int axis) const -> int { return int(shared_step(uint2(metal::abs(int2(steps[0][axis], steps[1][axis]))))); }

MEANING("Sides of a tile with each open one, 0, laid square to the other") static inline auto tile_sides(const metal::float2x2 sides) -> metal::float2x2 {
    const bool2 held(metal::any(sides[0] != 0.0F), metal::any(sides[1] != 0.0F));
    const float2 right = held.x ? sides[0] : held.y ? float2(sides[1].y, -sides[1].x) : float2(1.0F, 0.0F);
    return {right, held.y ? sides[1] : float2(-right.y, right.x)};
}

static inline auto tile_axes(const metal::float2x2 sides) -> metal::float2x2 {
    const metal::float2x2 whole = tile_sides(sides);
    return {metal::normalize(whole[0]), metal::normalize(whole[1])};
}

static inline auto tile_axes(const metal::float2x3 sides) -> metal::float3x3 {
    const auto beside = [](const float3 side) { return metal::any(side.xy != 0.0F) ? float3(-side.y, side.x, 0.0F) : float3(1.0F, 0.0F, 0.0F); };
    const float3 along = metal::normalize(metal::any(sides[0] != 0.0F) ? sides[0] : metal::any(sides[1] != 0.0F) ? beside(sides[1]) : float3(1.0F, 0.0F, 0.0F));
    const float3 down = metal::normalize(metal::any(sides[1] != 0.0F) ? sides[1] : beside(along));
    return metal::float3x3(along, down, metal::cross(along, down));
}

static inline auto inverted(const metal::float2x2 held) -> metal::float2x2 {
    const float area = metal::determinant(held);
    return area != 0.0F ? metal::float2x2(float2(held[1].y, -held[0].y), float2(-held[1].x, held[0].x)) * (1.0F / area)
                        : metal::transpose(held) * safe_div(1.0F, metal::length_squared(held[0]) + metal::length_squared(held[1]));
}

MEANING("Two shortest steps between the places two steps reach, one of them 0 where there is but one") static inline auto shortest_steps(const metal::float2x2 cell) -> metal::float2x2 {
    struct Reduced {
        metal::float2x2 steps;
        bool settled;
    };

    return fold(
        Steps<16U>(),
        Reduced{cell, false},
        [](const uint, const Reduced held) {
            const bool ordered = metal::length_squared(held.steps[0]) <= metal::length_squared(held.steps[1]);
            const float2 shorter = held.steps[int(!ordered)];
            const float2 longer = held.steps[int(ordered)];
            const float times = metal::rint(safe_div(metal::dot(shorter, longer), metal::length_squared(shorter)));
            return Reduced{metal::float2x2(shorter, longer - times * shorter), times == 0.0F};
        },
        [](const Reduced held) { return !held.settled; })
        .steps;
}

MEANING("Whole cells that lie nearest the two sides of a tile, each counted in cells, 0 for an open side") static inline auto lattice_tiling(const metal::float2x2 sides) -> Lattice_tiling {
    struct Shared {
        int2 up;
        int2 level;
    };

    const auto fitted = [&] {
        const metal::float2x2 tile = shortest_steps(sides);
        const auto counted = [](const float cells) { return metal::copysign(shading_pattern_repeat_count(metal::abs(cells)), cells); };
        const auto whole = [&](const float2 side) {
            const float2 near = metal::rint(side);
            const float2 upright = metal::abs(side.x) >= metal::abs(side.y) ? float2(counted(side.x), 0.0F) : float2(0.0F, counted(side.y));
            return near.x * near.y == 0.0F ? upright : near;
        };
        const float area = metal::determinant(tile);
        const float2 first = whole(tile[0]);
        const float2 met = whole(tile[1]);
        const float beside = metal::copysign(metal::max(metal::rint(safe_div(metal::length(tile[1]), metal::length(first))), 1.0F), area);
        const float2 second = area == 0.0F || area * wedge(first, met) > 0.0F ? met : beside * float2(-first.y, first.x);
        const auto stepped = [](const uint, const Shared held) { return Shared{held.level, held.up - held.up.y / held.level.y * held.level}; };
        const Shared last = fold(Steps<40U>(), Shared{int2(second), int2(first)}, stepped, [](const Shared held) { return held.level.y != 0; });
        const int across = metal::abs(last.level.x) + (last.up.y == 0 ? metal::abs(last.up.x) : 0);
        const int aside = last.up.y > 0 ? last.up.x : last.up.y < 0 ? -last.up.x : 0;
        return Lattice_tiling{metal::float2x2(1.0F) + (metal::float2x2(first, second) - tile) * inverted(tile), int2(across, metal::abs(last.up.y)), across > 0 ? aside % across : aside};
    };
    const Lattice_tiling open{metal::float2x2(1.0F), int2(0), 0};
    return metal::any(sides[0] != 0.0F) || metal::any(sides[1] != 0.0F) ? fitted() : open;
}

MEANING("Lattice of two steps as the tile takes it. A second step of 0 makes lines one step apart that never end") static inline auto repeating(
    const metal::float2x2 cell, const Pattern_period period, const float angle = 0.0F) -> Repeating_lattice {
    const float2 turn = bearing(angle);
    const shading_pattern_steps steps{cell[0], cell[1], angle};
    const shading_pattern_fit fit = shading_pattern_fitted(shading_pattern_steps_turned(steps, turn.x, turn.y), period.length.x, period.length.y, period.stretch);
    const metal::float2x2 reach(float2(fit.across.x, fit.across.y), float2(fit.down.x, fit.down.y));
    const metal::float2x2 frame = rotation(turn);
    const metal::float2x2 stated = metal::transpose(frame) * reach;
    const metal::float2x2 laid = inverted(reach) * frame;
    const bool2 closed((fit.closes & shading_pattern_side_flags_across) != 0U, (fit.closes & shading_pattern_side_flags_down) != 0U);
    return {
        laid * cell,
        inverted(tile_sides(cell)) * stated,
        stated,
        laid,
        metal::select(float2(0.0F), period.length, closed),
        {{int2(int(fit.across.along), int(fit.across.up)), int2(int(fit.down.along), int(fit.down.up))}}
    };
}

static inline auto repeating(const shading_pattern_steps steps, const Pattern_period period) -> Repeating_lattice {
    return repeating(metal::float2x2(float2(steps.along), float2(steps.up)), period, steps.angle);
}

// --- [GUIDES]

inline auto Strand_guide::fitted(const metal::float2x2 steps) const -> Repeating_lattice {
    const metal::float2x2 frame = tile_axes(tile);
    const Repeating_lattice lattice = repeating(inverted(frame) * steps, {float2(metal::length(tile[0]), metal::length(tile[1])), stretch});
    return with<&Repeating_lattice::cell>(lattice, frame * lattice.cell);
}

inline auto Repeating_guide::row(const float index) const -> int { return wrapped_index(int(index), rows); }

MEANING("Guide along and across two ways in the plane of a place, which closes the tile that place lies on unless nothing repeats") [[gnu::always_inline]] static inline auto straight_guide(
    const Surface_location& at, const metal::float2x2 axes, const Pattern_period period = {}) -> Strand_guide {
    const bool closes = metal::any(period.length > 0.0F);
    return {plane_axis(at, axes[0]), plane_axis(at, axes[1]), false, period.stretch, closes ? metal::transpose(axes) * at.tile() : metal::float2x2(0.0F)};
}

[[gnu::always_inline]] static inline auto straight_guide(const Surface_location& at, const float angle, const Pattern_period period = {}) -> Strand_guide {
    return straight_guide(at, rotation(angle), period);
}

MEANING("Guide whose pattern closes the tile, step holding the meters along and across it after which that pattern comes round, 0 where it never does") [[gnu::always_inline]] static inline auto
straight_guide(const Surface_location& at, const float angle, const float2 step, const Pattern_period period) -> Repeating_guide {
    const bool beside = step.x <= 0.0F && step.y > 0.0F;
    const metal::float2x2 steps(float2(beside ? step.y : step.x, 0.0F), float2(0.0F, beside ? 0.0F : step.y));
    const Repeating_lattice tile = repeating(steps, period.on(at), beside ? angle + M_PI_2_F : angle);
    const metal::float2x2 stated = metal::transpose(tile.stated);
    const metal::float2x2 axes = beside ? metal::float2x2(-stated[1], stated[0]) : stated;
    const float2 change(metal::length(axes[0]), metal::length(axes[1]));
    const metal::float2x2 taken(axes[0] / change.x, axes[1] / change.y);
    return {straight_guide(at, taken, period), step / change, beside ? tile.columns() : tile.rows()};
}

MEANING("Place measured from the nearest of its copies one step apart, or from the one past it on each axis asked for. A step of 0 leaves it alone") static inline auto from_nearest(
    const Dual_vector<2, 2> offset, const float2 step, const float2 beyond = 0.0F) -> Dual_vector<2, 2> {
    const float2 steps = safe_div(offset.value(), step);
    const float2 nearest = metal::rint(steps);
    return offset - (nearest + metal::copysign(beyond, steps - nearest)) * step;
}

MEANING("Folds the copies of a place around a point, up to two on each axis it repeats along") template <typename State, typename Visit>
[[gnu::always_inline]] static inline auto over_copies(const Dual_vector<2, 2> offset, const float2 step, const State start, const Visit visit) -> State {
    constexpr uint copies = 4U;
    return fold(Steps<copies>(), start, [&](const uint copy, const State held) __attribute__((always_inline)) {
        const float2 beyond = float2(uint2(copy, copy >> 1U) & 1U);
        return metal::all(step >= FLT_MIN * beyond) ? visit(from_nearest(offset, step, beyond), held) : held;
    });
}

MEANING("Folds offsets in {-1, 0, 1} along each active axis, starting at 0") template <typename State, typename Visit>
[[gnu::always_inline]] static inline auto over_neighbors(const bool2 active, const State start, const Visit visit) -> State {
    const uint2 span = metal::select(uint2(1U), uint2(3U), active);
    const uint count = span.x * span.y;
    const int2 low = metal::select(int2(0), int2(1), active);
    return fold(Steps<9U>(count), start, [&](const uint index, const State held) __attribute__((always_inline)) {
        const uint at = (index + count / 2U) % count;
        return visit(int2(uint2(at % span.x, at / span.x)) - low, held);
    });
}

[[gnu::always_inline]] static inline auto round_guide(const Surface_location& at, const float2 center) -> Strand_guide {
    const Dual_vector<2, 2> offset = in_plane(at) - center;
    return {metal::length_squared(offset.value()) > 0.0F ? turn(offset[0], offset[1]) : Dual<2>(), length(offset), true};
}

[[gnu::always_inline]] static inline auto arc_guide(const Surface_location& at, const float angle, const float radius) -> Strand_guide {
    constexpr float widest = M_PI_F / 3.0F;
    const float2 border = bearing(widest);
    const Strand_guide path = straight_guide(at, angle);
    const float lane = metal::rint(path.along.value / (2.0F * border.y * radius));
    const float sine = path.along.value / radius - 2.0F * border.y * lane;
    const float cosine = metal::sqrt((1.0F - sine) * (1.0F + sine));
    const float bend = 1.0F / (radius * cosine * cosine * cosine);
    const Dual<2> bow = path.along.mapped(radius * (cosine - border.x), -sine / cosine, -bend);
    return {path.along.mapped(radius * (2.0F * widest * lane + metal::asin(sine)), 1.0F / cosine, sine * bend), path.across - bow * metal::cospi(lane), false};
}

#endif
