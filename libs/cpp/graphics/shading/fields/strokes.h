#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "coverage.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Stroke_marks {
    float length PARAMETER(parameter_unit_one, 0.0F, 256.0F, "Longest stroke in spacings of its rows, 0 for a line without ends") USUAL(0.0F, 14.0F);
    float width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Widest stroke as a share of the spacing");
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness the strokes begin at");
    float full PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Darkness they reach their full width at");
    float breaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness below which strokes shorten too, so lines break into dashes and dots in the light. 0 keeps their length");
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its cell in which a stroke lies away from the middle");
    float shortening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the length the shortest strokes lack where they end") USUAL(0.3F, 0.6F);
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the width the thinnest strokes lack") USUAL(0.2F, 0.5F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the spacing in which a whole row of strokes lies away from its place. Lines without ends keep theirs") USUAL(0.0F, 1.0F);
    float leaning PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Farthest a stroke turns away from its row to either side") USUAL(0.0F, 0.05F);
    packed_float2 pressure MEANING("Share of its width a stroke has where it begins and where it ends, 0 for a point");
    packed_float2 taper MEANING("Share of its length over which a stroke gains its full width, and over which it loses it");
} Stroke_marks;

static_assert(sizeof(Stroke_marks) == 56U && alignof(Stroke_marks) == 4U);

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

struct Own_number {
    auto operator()(const int2 mark, const bool) const -> int2 { return mark; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto straight_rows(const float2 point, const float2 heading, const float spacing, const float pitch) -> Ruled_place {
    const float2 along = heading / (spacing * pitch);
    const float2 across = float2(-heading.y, heading.x) / spacing;
    return {float2(metal::dot(along, point), metal::dot(across, point)), along, across};
}

static inline auto stroke_width(const Stroke_marks marks, const float darkness) -> float {
    return metal::min(marks.width * metal::smoothstep(marks.onset, metal::max(marks.full, marks.onset + FLT_EPSILON), darkness), 1.0F);
}

static inline auto stroke_reach(const Stroke_marks marks, const float pitch, const float darkness) -> float {
    const float drawn = marks.breaking > 0.0F ? metal::saturate(darkness / marks.breaking) : 1.0F;
    return metal::max((marks.length > 0.0F ? marks.length : pitch) * drawn, stroke_width(marks, darkness));
}

static inline auto stroke_ends(const Stroke_marks marks, const float darkness) -> bool { return marks.length > 0.0F || darkness < marks.breaking; }

static inline auto stroke_share(const Stroke_marks marks, const float pitch, const float darkness) -> float {
    const float width = stroke_width(marks, darkness) * (1.0F - 0.5F * marks.thinning);
    const float pressed = 1.0F - 0.5F * metal::dot(1.0F - float2(marks.pressure), float2(marks.taper));
    const float drawn = metal::min(stroke_reach(marks, pitch, darkness) * (1.0F - 0.5F * marks.shortening) / pitch, 1.0F) * pressed;
    return stroke_ends(marks, darkness) ? width * drawn : width;
}

template <typename Number = Own_number>
static inline auto stroke_coverage(const Stroke_marks marks, const Ruled_place place, const float darkness, const uint field, const Number number = {}) -> float {
    constexpr uint2 most(9U, 5U);
    const float rows = metal::length(place.across);
    const float marked = safe_div(wedge(place.along, place.across), rows, 1.0F);
    const float skew = safe_div(metal::dot(place.along, place.across), rows * rows);
    const float pitch = place.pitch();
    const float width = stroke_width(marks, darkness) / rows;
    const bool ends = stroke_ends(marks, darkness);
    const bool loose = marks.jitter > 0.0F || marks.shortening > 0.0F || marks.thinning > 0.0F;
    const bool stirred = ends && (marks.unevenness > 0.0F || marks.leaning > 0.0F);
    const float reach = 0.5F * stroke_reach(marks, pitch, darkness) / rows;
    const float turned = metal::tan(marks.leaning);
    const auto swept = [&](const float along, const float drawn) {
        const float2 from(along + reach, 2.0F * reach * drawn - along - reach);
        const float2 grown = metal::smoothstep(float2(0.0F), metal::max(2.0F * reach * drawn * float2(marks.taper), 1.0F), from);
        const float2 pressed = metal::mix(float2(marks.pressure), float2(1.0F), grown);
        return float2(pressed.x * pressed.y, metal::saturate(0.5F + metal::min(from.x, from.y)));
    };
    const auto drawn = [&] {
        const float2 strayed = 0.5F * marks.jitter + float2(0.0F, ends ? 0.5F * marks.unevenness + turned * reach * rows : 0.0F);
        const float2 window = metal::min(strayed + float2(ends ? (reach + 0.5F) * metal::abs(marked) : 0.0F, 0.5F * (width + 1.0F) * rows), 0.5F * float2(most));
        const float2 center(ends ? place.cell.x : 0.0F, place.cell.y);
        const int2 first = int2(metal::ceil(center - window));
        const uint2 count = metal::min(uint2(metal::max(int2(metal::floor(center + window)) - first + 1, 0)), most);
        const float2 inked = fold(Steps<most.x * most.y>(count.x * count.y), float2(0.0F), [&](const uint index, const float2 held) {
            const uint place_in_row = index % count.x;
            const int2 cell = first + int2(uint2(place_in_row, index / count.x));
            const int2 own = loose || stirred ? number(cell, ends) : cell;
            const float4 draws = loose ? unit_draws(own, field) : float4(0.5F);
            const float row = stirred ? marks.unevenness * (unit_draws(int2(own.y), branch(field, 1U)).x - 0.5F) : 0.0F;
            const float lean = stirred ? turned * (2.0F * unit_draws(own, branch(field, 2U)).x - 1.0F) : 0.0F;
            const float2 offset = place.cell - float2(cell) - marks.jitter * (draws.xy - 0.5F) - float2(0.0F, row);
            const float along = (offset.x - offset.y * skew) / marked;
            const float2 shape = ends ? swept(along, metal::fma(-marks.shortening, draws.z, 1.0F)) : float2(1.0F);
            const float covered = shape.y * outline_coverage(offset.y / rows - lean * along, width * shape.x * metal::fma(-marks.thinning, draws.w, 1.0F), 1.0F);
            return place_in_row == 0U ? float2(held.x + held.y, covered) : float2(held.x, metal::max(held.y, covered));
        });
        return metal::saturate(inked.x + inked.y);
    };
    const float resolved = 1.0F - metal::smoothstep(0.25F, 0.5F, rows);
    const float mean = stroke_share(marks, pitch, darkness);
    return width <= 0.0F ? 0.0F : resolved > 0.0F ? metal::mix(mean, drawn(), resolved) : mean;
}

#endif
