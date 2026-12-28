#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Pattern_steps {
    packed_float2 along MEANING("Step in meters after which the pattern comes round again, in its own upright frame, 0 where nothing repeats");
    packed_float2 up MEANING("Such a step in another direction, 0 for lines that stand one step apart and never end");
    float angle MEANING("Radians its frame is turned from right and down");
} Pattern_steps;

typedef struct Pattern_reach {
    float along MEANING("Times the first step is taken from one edge of a tile to the opposite one");
    float up MEANING("Times the second is");
    float x MEANING("Meters to the right in the pattern as stated for each meter from edge to edge");
    float y MEANING("Meters down in it");
} Pattern_reach;

typedef enum __attribute__((flag_enum)) pattern_side_flags : uint32_t {
    pattern_side_flags_across MEANING("Left meets right") = 1U << 0U,
    pattern_side_flags_down MEANING("Top meets bottom") = 1U << 1U
} pattern_side_flags;

typedef struct Pattern_fit {
    Pattern_reach across;
    Pattern_reach down;
    float change MEANING("Largest share a distance between its lines changes by. A lean counts 4 times its tangent, so 1 degree weighs as much as 7%");
    uint32_t closes MEANING("pattern_side_flags of the sides the pattern comes round on");
} Pattern_fit;

typedef struct Pattern_turned {
    packed_float2 along;
    packed_float2 up;
    float cosine;
    float sine;
} Pattern_turned;

static_assert(sizeof(Pattern_steps) == 20U && alignof(Pattern_steps) == 4U);
static_assert(sizeof(Pattern_reach) == 16U && sizeof(Pattern_fit) == 40U && sizeof(Pattern_turned) == 24U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COUNTS]

MEANING("Whole number whose share of a length lies nearest the length over times") static inline float pattern_repeat_count(const float times, const float whole) {
    const float count = (times - whole) * (2.0F * whole + 1.0F) > whole ? whole + 1.0F : whole;
    return count < 16777216.0F ? count : 16777216.0F;
}

MEANING("Largest change that still closes a pattern for an author who allows a stretch. At 1 every pattern closes") static inline float pattern_most_change(const float stretch) {
    return stretch < 1.0F ? stretch + 1.0F / 16384.0F : 1.0e30F;
}

// --- [FITTING]

static inline Pattern_turned pattern_turned(const Pattern_steps steps, const float cosine, const float sine) {
    const Pattern_turned turned = {
        {cosine * steps.along.x - sine * steps.along.y, sine * steps.along.x + cosine * steps.along.y}, {cosine * steps.up.x - sine * steps.up.y, sine * steps.up.x + cosine * steps.up.y}, cosine, sine
    };
    return turned;
}

static inline bool pattern_is_crossed(const Pattern_turned lines) { return lines.up.x * lines.up.x + lines.up.y * lines.up.y > 0.0F; }

static inline Pattern_reach pattern_reached(const Pattern_turned lines, const float width, const float height, const float along, const float up) {
    const float square = lines.along.x * lines.along.x + lines.along.y * lines.along.y;
    const float met = width * lines.along.x + height * lines.along.y;
    const bool passes = along * along > 0.0F;
    const float scale = passes ? along * square / met : 1.0F;
    const float slack = passes ? 0.0F : -met / square;
    const bool crossed = pattern_is_crossed(lines);
    const float x = crossed ? along * lines.along.x + up * lines.up.x : width * scale + slack * lines.along.x;
    const float y = crossed ? along * lines.along.y + up * lines.up.y : height * scale + slack * lines.along.y;
    const Pattern_reach reached = {along, up, x / (width + height), y / (width + height)};
    return reached;
}

static inline float pattern_line_change(const float ahead, const float aside) {
    const float spacing = __builtin_fabsf(1.0F / __builtin_sqrtf(ahead * ahead + aside * aside) - 1.0F);
    const float lean = 4.0F * __builtin_fabsf(aside) / ahead;
    return ahead <= 0.0F ? __FLT_MAX__ : lean > spacing ? lean : spacing;
}

static inline Pattern_fit pattern_joined(const Pattern_turned lines, const Pattern_reach across, const Pattern_reach down, const uint32_t closes) {
    const float cosine = lines.cosine;
    const float sine = lines.sine;
    const packed_float2 own = {cosine * across.x + sine * across.y, cosine * down.x + sine * down.y};
    const packed_float2 other = {cosine * across.y - sine * across.x, cosine * down.y - sine * down.x};
    const float apart = pattern_line_change(cosine * own.x + sine * own.y, cosine * own.y - sine * own.x);
    const float over = pattern_is_crossed(lines) ? pattern_line_change(cosine * other.y - sine * other.x, cosine * other.x + sine * other.y) : 0.0F;
    const float change = apart > over ? apart : over;
    const Pattern_fit fit = {across, down, across.x * down.y > across.y * down.x ? change : __FLT_MAX__, closes};
    return fit;
}

static inline Pattern_fit pattern_closer(const Pattern_fit held, const Pattern_fit next) { return next.change < held.change ? next : held; }

static inline float pattern_row(const Pattern_turned lines, const float x, const float y, const float beside) {
    return pattern_is_crossed(lines) ? __builtin_rintf((lines.along.x * y - lines.along.y * x) / (lines.along.x * lines.up.y - lines.along.y * lines.up.x)) + beside : 0.0F;
}

static inline float pattern_column(const Pattern_turned lines, const bool level, const float x, const float y, const float up) {
    const bool crossed = pattern_is_crossed(lines);
    const float across = lines.along.x * (crossed && !level ? 16.0F : 1.0F);
    const float down = lines.along.y * (crossed && level ? 16.0F : 1.0F);
    return __builtin_floorf(((x - up * lines.up.x) * across + (y - up * lines.up.y) * down) / (lines.along.x * across + lines.along.y * down));
}

static inline Pattern_fit pattern_across_row(const Pattern_turned lines, const float width, const float x, const float y, const float up, const Pattern_reach down) {
    const float column = pattern_column(lines, true, x, y, up);
    const uint32_t both = pattern_side_flags_across | pattern_side_flags_down;
    return pattern_closer(
        pattern_joined(lines, pattern_reached(lines, width, 0.0F, column, up), down, both), pattern_joined(lines, pattern_reached(lines, width, 0.0F, column + 1.0F, up), down, both));
}

static inline Pattern_fit pattern_across_down(const Pattern_turned lines, const float width, const Pattern_reach down) {
    const float x = width * down.y;
    const float y = -width * down.x;
    const Pattern_fit below = pattern_closer(
        pattern_across_row(lines, width, width, 0.0F, pattern_row(lines, width, 0.0F, -1.0F), down), pattern_across_row(lines, width, width, 0.0F, pattern_row(lines, width, 0.0F, 0.0F), down));
    const Pattern_fit above = pattern_closer(
        pattern_across_row(lines, width, width, 0.0F, pattern_row(lines, width, 0.0F, 1.0F), down), pattern_across_row(lines, width, width, 0.0F, pattern_row(lines, width, 0.0F, 2.0F), down));
    return pattern_closer(pattern_closer(below, above), pattern_across_row(lines, width, x, y, pattern_row(lines, x, y, 0.0F), down));
}

static inline Pattern_fit pattern_both_row(const Pattern_turned lines, const float width, const float height, const float beside) {
    const float up = pattern_row(lines, 0.0F, height, beside);
    const float column = pattern_column(lines, false, 0.0F, height, up);
    return pattern_closer(
        pattern_across_down(lines, width, pattern_reached(lines, 0.0F, height, column, up)), pattern_across_down(lines, width, pattern_reached(lines, 0.0F, height, column + 1.0F, up)));
}

static inline Pattern_fit pattern_both_sides(const Pattern_turned lines, const float width, const float height) {
    return pattern_closer(pattern_closer(pattern_both_row(lines, width, height, -1.0F), pattern_both_row(lines, width, height, 0.0F)),
        pattern_closer(pattern_both_row(lines, width, height, 1.0F), pattern_both_row(lines, width, height, 2.0F)));
}

static inline Pattern_fit pattern_alone(const Pattern_turned lines, const Pattern_reach reach, const bool level) {
    const Pattern_reach right = {0.0F, 0.0F, 1.0F, 0.0F};
    const Pattern_reach down = {0.0F, 0.0F, 0.0F, 1.0F};
    const Pattern_reach turned = {0.0F, 0.0F, level ? -reach.y : reach.y, level ? reach.x : -reach.x};
    return level ? pattern_closer(pattern_joined(lines, reach, down, pattern_side_flags_across), pattern_joined(lines, reach, turned, pattern_side_flags_across))
                 : pattern_closer(pattern_joined(lines, right, reach, pattern_side_flags_down), pattern_joined(lines, turned, reach, pattern_side_flags_down));
}

static inline Pattern_fit pattern_one_row(const Pattern_turned lines, const float width, const float height, const float beside) {
    const bool level = width > 0.0F;
    const float up = pattern_row(lines, width, height, beside);
    const float column = pattern_column(lines, level, width, height, up);
    return pattern_closer(pattern_alone(lines, pattern_reached(lines, width, height, column, up), level), pattern_alone(lines, pattern_reached(lines, width, height, column + 1.0F, up), level));
}

static inline Pattern_fit pattern_one_side(const Pattern_turned lines, const float width, const float height) {
    return pattern_closer(pattern_closer(pattern_one_row(lines, width, height, -1.0F), pattern_one_row(lines, width, height, 0.0F)),
        pattern_closer(pattern_one_row(lines, width, height, 1.0F), pattern_one_row(lines, width, height, 2.0F)));
}

MEANING("Nearest pattern that comes round on the sides of a tile, or on one of them, within the change its author allows. A side of 0 stays open") static inline Pattern_fit pattern_fitted(
    const Pattern_turned lines, const float width, const float height, const float stretch) {
    const float most = pattern_most_change(stretch);
    const bool repeats = lines.along.x * lines.along.x + lines.along.y * lines.along.y > 0.0F;
    const Pattern_fit open = {{0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}, 0.0F, 0U};
    const Pattern_fit none = {open.across, open.down, __FLT_MAX__, 0U};
    const Pattern_fit both = repeats && width > 0.0F && height > 0.0F ? pattern_both_sides(lines, width, height) : none;
    const Pattern_fit across = both.change > most && repeats && width > 0.0F ? pattern_one_side(lines, width, 0.0F) : both;
    const Pattern_fit down = across.change > most && repeats && height > 0.0F ? pattern_one_side(lines, 0.0F, height) : across;
    return down.change > most ? open : down;
}

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Pattern_period {
    float2 length;
    float stretch;

    Pattern_period(const float2 span = 0.0F, const float most = 1.0F)
        : length(span), stretch(most) {}
};

struct Lattice_repeat {
    float2 count;
    float2 pitch;

    static auto fitted(const Pattern_period period, const float2 pitch, const float2 unit = float2(1.0F)) -> Lattice_repeat {
        const float2 module = pitch * unit;
        const float2 times = metal::select(float2(0.0F), safe_div(period.length, module), period.length > 0.0F && module > 0.0F);
        const float2 whole = metal::floor(times);
        const float2 nearest(pattern_repeat_count(times.x, whole.x), pattern_repeat_count(times.y, whole.y));
        const bool2 closes = metal::abs(times / metal::max(nearest, 1.0F) - 1.0F) <= pattern_most_change(period.stretch);
        const float2 count = unit * metal::select(float2(0.0F), nearest, closes);
        return {count, metal::select(pitch, period.length / metal::max(count, 1.0F), count > 0.0F)};
    }

    auto wrapped(const float2 index) const -> float2 { return metal::select(index, index - count * metal::floor((index + 0.5F) / metal::max(count, 1.0F)), count > 0.0F); }

    auto key(const float2 index, const uint field, const uint stream) const -> uint4 { return pcg(uint4(as_type<uint2>(int2(wrapped(index))), field, stream)); }
};

MEANING("Steps between copies of one thing on a tile: the pitch stated as the tile takes it, or the tile itself where none is, 0 on a side that never repeats") static inline auto copy_steps(
    const Pattern_period period, const float2 pitch) -> float2 {
    return metal::select(period.length, Lattice_repeat::fitted(period, pitch).pitch, pitch > 0.0F);
}

MEANING("Steps of upright rows and columns, or of either alone where the other distance is 0") static inline auto grid_steps(const float2 pitch, const float angle = 0.0F) -> Pattern_steps {
    const bool crossed = pitch.x > 0.0F;
    return {crossed ? float2(pitch.x, 0.0F) : float2(0.0F, pitch.y), crossed ? float2(0.0F, pitch.y) : float2(0.0F), angle};
}

MEANING("Number of a repeat of so many that stands for the one given, itself where nothing repeats") static inline auto wrapped_index(const int index, const int count) -> int {
    const int left = count > 0 ? index % count : index;
    return left < 0 && count > 0 ? left + count : left;
}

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
        const int2 first = metal::any(across != 0) ? across : int2(down.y, -down.x);
        const int2 second = metal::any(down != 0) ? down : int2(-across.y, across.x);
        const Product area = crossed(first, second);
        const auto turns = [](const Product share, const Product whole) { return int(share / whole) - int(share % whole != 0 && (share < 0) != (whole < 0)); };
        const auto rowed = [&] {
            const int2 row = site - down * turns(crossed(first, site), area);
            return row - across * turns(Product(row.x) * Product(first.x) + Product(row.y) * Product(first.y), Product(first.x) * Product(first.x) + Product(first.y) * Product(first.y));
        };
        return area != 0 ? rowed() : site;
    }

    auto wrapped(const int2 site, const int halvings = 0) const -> int2 {
        constexpr int narrow = 1 << 15;
        const int cells = 1 << halvings;
        const int2 halved(cells, cells);
        const int2 across = steps[0] * halved;
        const int2 down = steps[1] * halved;
        const int2 widest = metal::max3(metal::abs(site), metal::abs(across), metal::abs(down));
        return metal::max(widest.x, widest.y) < narrow ? homeward<int>(site, across, down) : homeward<long>(site, across, down);
    }

    auto rows() const -> int;

    auto columns() const -> int;

    auto cells() const -> int2 {
        const int2 across = metal::abs(steps[0]);
        const int2 down = metal::abs(steps[1]);
        return metal::all(metal::min(across, down) == 0) ? across + down : int2(0);
    }

    auto homed(const float2 own) const -> float2 { return own - stated * (period * metal::floor(safe_div(laid * own, period) + 0x1p-14F)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto shared_step(const uint2 steps) -> uint {
    return fold(Steps<40U>(), steps, [](const uint, const uint2 pair) { return uint2(pair.y, pair.x % pair.y); }, [](const uint2 pair) { return pair.y > 0U; }).x;
}

MEANING("Rows of its first step that differ before the tile comes round, 0 where they never do") inline auto Repeating_lattice::rows() const -> int {
    return int(shared_step(uint2(metal::abs(int2(steps[0].y, steps[1].y)))));
}

MEANING("Times its first step is taken before the tile comes round, for lines one step apart the lines that differ") inline auto Repeating_lattice::columns() const -> int {
    return int(shared_step(uint2(metal::abs(int2(steps[0].x, steps[1].x)))));
}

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

static inline auto inverted(const metal::float2x2 held) -> metal::float2x2 { return metal::float2x2(float2(held[1].y, -held[0].y), float2(-held[1].x, held[0].x)) * (1.0F / metal::determinant(held)); }

struct Lattice_tiling {
    metal::float2x2 laid MEANING("Takes a place counted in cells to one where whole cells lie from edge to edge of the tile");
    int2 period MEANING("Cells after which the first axis and the second come round, 0 for never");
    int slant MEANING("Cells the first axis has moved over each time the second comes round");
};

MEANING("Whole cells that lie nearest the two sides of a tile, each counted in cells, 0 for an open side") static inline auto lattice_tiling(const metal::float2x2 sides) -> Lattice_tiling {
    struct Shared {
        int2 up;
        int2 level;
    };

    const auto fitted = [&] {
        const auto rounded = [](const uint, const metal::float2x2 held) {
            const float2 squared(metal::length_squared(held[0]), metal::length_squared(held[1]));
            const float turns = metal::rint(safe_div(metal::dot(held[0], held[1]), metal::min(squared.x, squared.y)));
            return squared.x > squared.y ? metal::float2x2(held[0] - turns * held[1], held[1]) : metal::float2x2(held[0], held[1] - turns * held[0]);
        };
        const metal::float2x2 tile = fold(Steps<6U>(), sides, rounded);
        const auto counted = [](const float cells) { return metal::copysign(pattern_repeat_count(metal::abs(cells), metal::floor(metal::abs(cells))), cells); };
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
        const auto inverse = [&] { return area != 0.0F ? inverted(tile) : metal::transpose(tile) * safe_div(1.0F, metal::length_squared(tile[0]) + metal::length_squared(tile[1])); };

        const auto stepped = [](const uint, const Shared held) { return Shared{held.level, held.up - held.up.y / held.level.y * held.level}; };
        const Shared last = fold(Steps<40U>(), Shared{int2(second), int2(first)}, stepped, [](const Shared held) { return held.level.y != 0; });
        const int across = metal::abs(last.level.x) + (last.up.y == 0 ? metal::abs(last.up.x) : 0);
        const int aside = last.up.y > 0 ? last.up.x : last.up.y < 0 ? -last.up.x : 0;
        return Lattice_tiling{metal::float2x2(1.0F) + (metal::float2x2(first, second) - tile) * inverse(), int2(across, metal::abs(last.up.y)), across > 0 ? aside % across : aside};
    };
    const Lattice_tiling open{metal::float2x2(1.0F), int2(0), 0};
    return metal::any(sides[0] != 0.0F) || metal::any(sides[1] != 0.0F) ? fitted() : open;
}

MEANING("Lattice of two steps as the tile takes it. A second step of 0 makes lines one step apart that never end") static inline auto repeating(
    const metal::float2x2 cell, const Pattern_period period, const float angle = 0.0F) -> Repeating_lattice {
    const float2 turn = bearing(angle);
    const Pattern_steps steps{cell[0], cell[1], angle};
    const Pattern_fit fit = pattern_fitted(pattern_turned(steps, turn.x, turn.y), period.length.x, period.length.y, period.stretch);
    const metal::float2x2 reach(float2(fit.across.x, fit.across.y), float2(fit.down.x, fit.down.y));
    const metal::float2x2 frame = rotation(turn);
    const metal::float2x2 stated = metal::transpose(frame) * reach;
    const metal::float2x2 laid = inverted(reach) * frame;
    const metal::float2x2 crossed = metal::any(cell[1] != 0.0F) ? cell : metal::float2x2(cell[0], float2(-cell[0].y, cell[0].x));
    const bool2 closed((fit.closes & pattern_side_flags_across) != 0U, (fit.closes & pattern_side_flags_down) != 0U);
    return {
        laid * cell,
        inverted(crossed) * stated,
        stated,
        laid,
        metal::select(float2(0.0F), period.length, closed),
        {{int2(int(fit.across.along), int(fit.across.up)), int2(int(fit.down.along), int(fit.down.up))}}
    };
}

static inline auto repeating(const Pattern_steps steps, const Pattern_period period) -> Repeating_lattice {
    return repeating(metal::float2x2(float2(steps.along), float2(steps.up)), period, steps.angle);
}

// --- [GUIDES]

struct Strand_guide {
    Dual<2> along;
    Dual<2> across;
    bool closed;
    float stretch MEANING("Most a regular spacing along it or across may change by to close that tile") = 1.0F;
    metal::float2x2 tile MEANING("Change of along and across from edge to edge of a repeating tile, to the right and down, 0 for a side that is open") = metal::float2x2(0.0F);

    auto repeats() const -> bool2 { return bool2(metal::any(tile[0] != 0.0F), metal::any(tile[1] != 0.0F)); }

    auto fitted(const metal::float2x2 steps) const -> Repeating_lattice {
        const metal::float2x2 frame = tile_axes(tile);
        const Repeating_lattice lattice = repeating(inverted(frame) * steps, {float2(metal::length(tile[0]), metal::length(tile[1])), stretch});
        return with<&Repeating_lattice::cell>(lattice, frame * lattice.cell);
    }

    auto closing(const Pattern_period period, const metal::float2x2 axes) const -> Strand_guide {
        const metal::float2x2 edges(float2(period.length.x, 0.0F), float2(0.0F, period.length.y));
        return with<&Strand_guide::stretch, &Strand_guide::tile>(*this, period.stretch, metal::transpose(axes) * edges);
    }

    auto steered(const Dual<2> offset) const -> Strand_guide { return with<&Strand_guide::across>(*this, across + offset); }

    auto metric() const -> metal::float2x2 { return {along.slope * (closed ? math_tau * across.value : 1.0F), across.slope}; }

    auto location() const -> Surface_location {
        const Dual<2> x = closed ? across * cospi(along * 2.0F) : along;
        const Dual<2> y = closed ? across * cospi(along * 2.0F - 0.5F) : across;
        const auto bend = [&](const int right, const int down) { return float3(x.curvature[right][down], y.curvature[right][down], 0.0F); };
        return {
            float3(x.value, y.value, 0.0F),
            float3(x.slope.x, y.slope.x, 0.0F),
            float3(x.slope.y, y.slope.y, 0.0F),
            1.0F,
            {{float3(closed ? float2(0.0F) : tile[0], 0.0F), float3(closed ? float2(0.0F) : tile[1], 0.0F)}},
            metal::float3x3(bend(0, 0), bend(0, 1), bend(1, 1))
        };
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

    auto row(const float index) const -> int { return wrapped_index(int(index), rows); }
};

static inline auto straight_guide(const Surface_location at, const float angle, const Pattern_period period = {}) -> Strand_guide {
    const metal::float2x2 axes = rotation(angle);
    return Strand_guide{plane_axis(at, axes[0]), plane_axis(at, axes[1]), false}.closing(period, axes);
}

MEANING("Guide whose pattern closes the tile, step holding the meters along and across it after which that pattern comes round, 0 where it never does") static inline auto straight_guide(
    const Surface_location at, const float angle, const float2 step, const Pattern_period period) -> Repeating_guide {
    const bool beside = step.x <= 0.0F && step.y > 0.0F;
    const metal::float2x2 steps(float2(beside ? step.y : step.x, 0.0F), float2(0.0F, beside ? 0.0F : step.y));
    const Repeating_lattice tile = repeating(steps, period, beside ? angle + M_PI_2_F : angle);
    const metal::float2x2 axes = metal::transpose(beside ? rotation(float2(0.0F, 1.0F)) * tile.stated : tile.stated);
    const float2 change(metal::length(axes[0]), metal::length(axes[1]));
    const metal::float2x2 taken(axes[0] / change.x, axes[1] / change.y);
    return {Strand_guide{plane_axis(at, taken[0]), plane_axis(at, taken[1]), false}.closing(period, taken), step / change, beside ? tile.columns() : tile.rows()};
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
    return fold(Steps<copies>(), start, [&](const uint copy, const State held) {
        const float2 beyond = float2(uint2(copy, copy >> 1U) & 1U);
        return metal::all(step >= FLT_MIN * beyond) ? visit(from_nearest(offset, step, beyond), held) : held;
    });
}

static inline auto round_guide(const Surface_location at, const float2 center) -> Strand_guide {
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F)) - center.x;
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F)) - center.y;
    const float squared = x.value * x.value + y.value * y.value;
    return {squared > 0.0F ? turn(x, y) : Dual<2>(), length(x, y), true};
}

static inline auto arc_guide(const Surface_location at, const float angle, const float radius) -> Strand_guide {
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
