#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "noise.h"
#include "shapes.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_hatch_most_dashes = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) shading_stroke_marks {
    float length PARAMETER(parameter_unit_one, 0.0F, 256.0F, "Longest stroke in spacings of its rows, 0 for a line without ends") USUAL(0.0F, 14.0F);
    float width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Widest stroke as a share of the spacing");
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness the strokes begin at");
    float full PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Darkness they reach their full width at. Below the onset they stand in the light and end toward the dark");
    float breaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness below which strokes shorten too, so lines break into dashes and dots in the light. 0 keeps their length");
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its cell in which a stroke lies away from the middle");
    float shortening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the length the shortest strokes lack where they end") USUAL(0.3F, 0.6F);
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the width the thinnest strokes lack") USUAL(0.2F, 0.5F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the spacing in which a whole row of strokes lies away from its place. Lines without ends keep theirs") USUAL(0.0F, 1.0F);
    float leaning PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Farthest a stroke turns away from its row to either side") USUAL(0.0F, 0.05F);
    packed_float2 pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its width a stroke has where it begins and where it ends, 0 for a point") LANES("start", "end");
    packed_float2 taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its length over which a stroke gains its full width, and over which it loses it") LANES("start", "end");
#ifdef __METAL_VERSION__
    MEANING("Width of its widest strokes at a darkness") auto width_at(const float darkness) const -> float {
        const float way = full - onset;
        const float drawn = metal::saturate((darkness - onset) / (way < 0.0F ? way : metal::max(way, FLT_EPSILON)));
        return metal::min(width * drawn * drawn * (3.0F - 2.0F * drawn), 1.0F);
    }

    MEANING("Length of its longest strokes at a darkness, in rows whose strokes follow one another by a pitch") auto length_at(const float pitch, const float darkness) const -> float {
        const float drawn = breaking > 0.0F ? metal::saturate(darkness / breaking) : 1.0F;
        return metal::max((length > 0.0F ? length : pitch) * drawn, width_at(darkness));
    }

    MEANING("Whether a stroke ends within its row at a darkness") auto ends(const float darkness) const -> bool { return length > 0.0F || darkness < breaking; }

    MEANING("Share of the paper the strokes cover on average") auto share(const float pitch, const float darkness) const -> float {
        const float pen = width_at(darkness) * (1.0F - 0.5F * thinning);
        const float pressed = 1.0F - 0.5F * metal::dot(1.0F - float2(pressure), float2(taper));
        const float drawn = metal::min(length_at(pitch, darkness) * (1.0F - 0.5F * shortening) / pitch, 1.0F) * pressed;
        return ends(darkness) ? pen * drawn : pen;
    }

    MEANING("Share of a pixel the strokes cover") template <typename Number = struct Stroke_numbers>
    auto coverage(struct Ruled_place place, float darkness, uint field, Number number = {}) const -> float;
#endif
} shading_stroke_marks;

static_assert(sizeof(shading_stroke_marks) == 56U && alignof(shading_stroke_marks) == 4U);

typedef struct SUBJECT(form) shading_hatch_family {
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of the lines, turning from the right of the paper to its top") USUAL(-1.5707963F, 1.5707963F);
    packed_float2 origin PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Point of the paper one line passes through and its first dash begins at");
    float spacing PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance from one line to the next. One line is left where it is wider than the paper");
    float shift PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Way along the line by which each next one begins later");
    float pen PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Width of a line at full darkness at any distance. 0 takes the share of the spacing the marks state") USUAL(0.0F, 8.0F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the spacing a line strays to a side");
    float wave PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Spacings along a line from one stray to the next") USUAL(1.0F, 16.0F);
    shading_stroke_marks marks;
    uint32_t dashes COUNTS("lengths") PARAMETER(parameter_unit_one, 0U, shading_hatch_most_dashes, "Lengths that repeat along each line. 0 draws the strokes the marks state");
    float lengths PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Lengths along the line in order, drawn above 0, left open below 0, and a round dot at 0")[shading_hatch_most_dashes];
} shading_hatch_family;

typedef struct shading_hatch_start {
    packed_float2 offset MEANING("Where one line and one repeat of a pattern begin, seen from the place points are measured from, in units of the pattern");
    int32_t line MEANING("Number of that line, modulo 2³², so its strays stay with it wherever points are measured from");
    int32_t repeat MEANING("Number of the repeat that begins there");
    int32_t wave MEANING("Number of the stray it lies in along the line");
    uint32_t share MEANING("Way from that stray to the next, out of 2³²");
} shading_hatch_start;

static_assert(sizeof(shading_hatch_family) == 116U && alignof(shading_hatch_family) == 4U);
static_assert(__builtin_offsetof(shading_hatch_family, marks) == 32U && __builtin_offsetof(shading_hatch_family, lengths) == 92U);
static_assert(sizeof(shading_hatch_start) == 24U && alignof(shading_hatch_start) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Spacings from one loose stroke of a row to the next") static inline float shading_hatch_pitch(const shading_stroke_marks marks) {
    const float run = 0.85F * marks.length;
    return run > 1.0F ? run : 1.0F;
}

#ifdef __METAL_VERSION__

struct Ruled_place {
    float2 cell;
    float2 along;
    float2 across;

    auto pitch() const -> float { return safe_div(metal::length_squared(across), metal::abs(wedge(along, across)), 1.0F); }

    auto turned(const int2 heading) const -> Ruled_place {
        const float2 turn = float2(heading);
        return {float2(metal::dot(turn, cell), wedge(turn, cell)), turn.x * along + turn.y * across, turn.x * across - turn.y * along};
    }
};

struct Stroke_numbers {
    int2 first MEANING("Number of the first stroke along its row, then of the first row") = 0;

    auto operator()(const int2 mark, const bool ended) const -> int2 { return as_type<int2>(as_type<uint2>(mark) + as_type<uint2>(int2(ended ? first.x : 0, first.y))); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STROKES]

static inline auto straight_rows(const float2 point, const float2 heading, const float spacing, const float pitch) -> Ruled_place {
    const float2 along = heading / (spacing * pitch);
    const float2 across = float2(-heading.y, heading.x) / spacing;
    return {float2(metal::dot(along, point), metal::dot(across, point)), along, across};
}

template <typename Number>
inline auto shading_stroke_marks::coverage(const Ruled_place place, const float darkness, const uint field, const Number number) const -> float {
    constexpr uint most_along = 9U;
    constexpr uint most_across = 5U;
    const uint2 most(most_along, most_across);
    const float rows = metal::length(place.across);
    const float marked = safe_div(wedge(place.along, place.across), rows, 1.0F);
    const float skew = safe_div(metal::dot(place.along, place.across), rows * rows);
    const float pitch = place.pitch();
    const float pen = width_at(darkness) / rows;
    const bool ended = ends(darkness);
    const bool loose = jitter > 0.0F || shortening > 0.0F || thinning > 0.0F;
    const bool stirred = ended && (unevenness > 0.0F || leaning > 0.0F);
    const float reach = 0.5F * length_at(pitch, darkness) / rows;
    const float turned = metal::tan(leaning);
    const auto swept = [&](const float along, const float drawn) {
        const float2 from(along + reach, 2.0F * reach * drawn - along - reach);
        const float2 grown = metal::smoothstep(float2(0.0F), metal::max(2.0F * reach * drawn * float2(taper), 1.0F), from);
        const float2 pressed = metal::mix(float2(pressure), float2(1.0F), grown);
        return float2(pressed.x * pressed.y, metal::saturate(0.5F + metal::min(from.x, from.y)));
    };
    const auto drawn = [&]() __attribute__((always_inline)) {
        const float2 strayed = 0.5F * jitter + float2(0.0F, ended ? 0.5F * unevenness + turned * reach * rows : 0.0F);
        const float2 window = metal::min(strayed + float2(ended ? (reach + 0.5F) * metal::abs(marked) : 0.0F, 0.5F * (pen + 1.0F) * rows), 0.5F * float2(most));
        const float2 center(ended ? place.cell.x : 0.0F, place.cell.y);
        const int2 first = int2(metal::ceil(center - window));
        const uint2 count = metal::min(uint2(metal::max(int2(metal::floor(center + window)) - first + 1, 0)), most);
        const float2 inked = fold(Steps<most_along * most_across>(count.x * count.y), float2(0.0F), [&](const uint index, const float2 held) {
            const uint place_in_row = index % count.x;
            const int2 cell = first + int2(uint2(place_in_row, index / count.x));
            const int2 own = loose || stirred ? number(cell, ended) : cell;
            const float4 draws = loose ? unit_draws(own, field) : float4(0.5F);
            const float row = stirred ? unevenness * (unit_draws(int2(own.y), branch(field, 1U)).x - 0.5F) : 0.0F;
            const float lean = stirred ? turned * (2.0F * unit_draws(own, branch(field, 2U)).x - 1.0F) : 0.0F;
            const float2 offset = place.cell - float2(cell) - jitter * (draws.xy - 0.5F) - float2(0.0F, row);
            const float along = (offset.x - offset.y * skew) / marked;
            const float2 shape = ended ? swept(along, metal::fma(-shortening, draws.z, 1.0F)) : float2(1.0F);
            const float covered = shape.y * outline_coverage(offset.y / rows - lean * along, pen * shape.x * metal::fma(-thinning, draws.w, 1.0F), 1.0F);
            return place_in_row == 0U ? float2(held.x + held.y, covered) : float2(held.x, metal::max(held.y, covered));
        });
        return metal::saturate(inked.x + inked.y);
    };
    const float resolved = 1.0F - metal::smoothstep(0.25F, 0.5F, rows);
    const float mean = share(pitch, darkness);
    return pen <= 0.0F ? 0.0F : resolved > 0.0F ? metal::mix(mean, drawn(), resolved) : mean;
}

// --- [HATCHES]

static inline auto hatch_grown(const shading_hatch_start start, const float grown, const uint parts) -> shading_hatch_start {
    const auto counted = [parts](const int count) { return as_type<int>(as_type<uint>(count) * parts); };
    return {float2(start.offset) / grown, counted(start.line), counted(start.repeat), as_type<int>(as_type<uint>(start.wave) * parts + metal::mulhi(start.share, parts)), start.share * parts};
}

[[gnu::always_inline]] static inline auto hatch_coverage(
    const shading_hatch_family family, const float2 point, const metal::float2x2 step, const float darkness, const uint field, const shading_hatch_start start = {}) -> float {
    const float2 heading = bearing(family.angle);
    const float2 side(-heading.y, heading.x);
    const auto along = [&](const float2 paper) { return float2(metal::dot(heading, paper), metal::dot(side, paper)) / family.spacing; };
    const float2 at = along(point - float2(start.offset) - float2(family.origin));
    const float2 right = along(step[0]);
    const float2 down = along(step[1]);
    const float2 across(right.y, down.y);
    const auto run = [&] {
        return fold(Steps<shading_hatch_most_dashes>(family.dashes), 0.0F, [&](const uint index, const float sum) { return sum + metal::abs(family.lengths[index]); }) / family.spacing;
    };
    const float repeat = family.dashes > 0U ? run() : shading_hatch_pitch(family.marks);
    const float skew = family.shift / family.spacing;
    const auto wandered = [&] {
        const float wave = metal::max(family.wave, FLT_EPSILON);
        const Lattice<2> near = lattice_at(float2(at.x / wave, metal::round(at.y))).shifted(float2(float(start.share) * 0x1p-32F, 0.0F));
        return family.wander * perlin_noise(with<&Lattice<2>::cell>(near, near.neighbor(int2(start.wave, start.line))), field);
    };
    const float strayed = family.wander > 0.0F ? wandered() : 0.0F;
    const float2 drawn(at.x, at.y + strayed);
    const shading_stroke_marks marks = family.pen > 0.0F ? with<&shading_stroke_marks::width>(family.marks, metal::min(family.pen * metal::length(across), 1.0F)) : family.marks;
    const float width = marks.width_at(darkness);
    const auto dashed = [&]() __attribute__((always_inline)) {
        const Ruled_place place{drawn, float2(right.x, down.x), across};
        const float round = metal::sqrt(width * marks.width);

        struct Drawn {
            float start;
            float lines;
            float dots;
        };

        const float inverse = 1.0F / family.spacing;
        const float2 reach(metal::abs(place.along.x) + metal::abs(place.along.y), metal::abs(place.across.x) + metal::abs(place.across.y));
        const float crowded = metal::smoothstep(0.5F, 1.0F, metal::max(reach.x / metal::max(repeat, FLT_MIN), reach.y));
        const auto row = [&](const float line, const float spread) {
            const float distance = place.cell.x - skew * line;
            const float beside = place.cell.y - line;
            const auto dot = [&](const float beginning) {
                const auto resolved = [&] {
                    const float2 offset(repeat * (metal::fract((distance - beginning) / repeat + 0.5F) - 0.5F), beside);
                    const float scale = 2.0F / round;
                    return disc_moments(scale * offset, scale * float2(place.along.x, place.across.x), scale * float2(place.along.y, place.across.y)).covered().value;
                };
                return crowded < 1.0F && round > 0.0F ? resolved() : 0.0F;
            };
            return fold(Steps<shading_hatch_most_dashes>(family.dashes), Drawn{0.0F, 0.0F, 0.0F}, [&](const uint index, const Drawn held) {
                const float length = inverse * family.lengths[index];
                const float inked = length > 0.0F ? periodic_area(held.start / repeat, length / repeat, distance / repeat, spread / repeat) : 0.0F;
                return Drawn{held.start + metal::abs(length), held.lines + inked, held.dots + (length == 0.0F ? dot(held.start) : 0.0F)};
            });
        };
        const auto ruled = [&](const float line, const Drawn coverage) { return outline_coverage(place.cell.y - line, width, reach.y) * coverage.lines + coverage.dots; };
        const float lower = metal::floor(place.cell.y);
        const auto resolved = [&] { return ruled(lower, row(lower, reach.x)) + ruled(lower + 1.0F, row(lower + 1.0F, reach.x)); };
        const auto averaged = [&] {
            const float dots = fold(Steps<shading_hatch_most_dashes>(family.dashes), 0.0F, [&](const uint index, const float sum) { return sum + float(family.lengths[index] == 0.0F); });
            return strip_coverage(place.cell.y, reach.y, width) * row(place.cell.y, reach.x + metal::abs(skew) * reach.y).lines + dots * disc_coverage(round, repeat);
        };
        return metal::saturate(crowded <= 0.0F ? resolved() : crowded >= 1.0F ? averaged() : metal::mix(resolved(), averaged(), crowded));
    };
    const auto stroked = [&] {
        const Ruled_place place{float2((drawn.x - skew * drawn.y) / repeat, drawn.y), (float2(right.x, down.x) - skew * across) / repeat, across};
        return marks.coverage(place, darkness, field, Stroke_numbers{int2(start.repeat, start.line)});
    };
    const auto unbroken = [&] { return strip_coverage(drawn.y, metal::abs(across.x) + metal::abs(across.y), width); };
    const bool loose = marks.ends(darkness) || marks.jitter > 0.0F || marks.thinning > 0.0F;
    return family.dashes > 0U ? dashed() : loose ? stroked() : unbroken();
}

#endif
