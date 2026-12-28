#pragma once

#include "frame.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/hatch.h"
#include "graphics/shading/fields/response.h"
#include "graphics/shading/fields/sample.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/value_scale.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/textures.h"
#else
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { chart_most_ranks = 1U << 12U, chart_rank_bins = 1U << 16U, chart_most_categories = 256U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PICTURES]

typedef enum __attribute__((enum_extensibility(closed))) chart_scaled_role : uint32_t {
    chart_scaled_role_values MEANING("Picture of the measured values"),
    chart_scaled_role_covered MEANING("How much of each pixel was measured, in the coverage lane. All of it where absent"),
    chart_scaled_role_labels MEANING("Coverage of the labels lines leave room for, in red"),
    chart_scaled_role_tones MEANING("Light on each pixel, as relief or streaks give it"),
    chart_scaled_role_tints MEANING("Straight linear color of each cell in place of the ramp, whose opacity stays"),
    chart_scaled_role_ranks MEANING("Values in rising order for a ranked scale. Made from the picture where absent"),
    chart_scaled_role_picture
} chart_scaled_role;

typedef enum __attribute__((enum_extensibility(closed))) chart_cell : uint32_t {
    chart_cell_rectangular,
    chart_cell_hexagonal MEANING("Hexagons that stand on a corner. Every second row lies half a cell along the scale across")
} chart_cell;

typedef struct chart_lattice {
    value_scale across MEANING("Values at the first and last edge of the cells. The cells between them are even on this scale, whatever scale the chart draws them on");
    value_scale up;
    uint32_t columns;
    uint32_t rows;
    uint32_t first MEANING("Column of the picture that holds the lowest cells. Columns run on from its last to its first, as in a ring");
    chart_cell cell;
} chart_lattice;

typedef struct chart_isolines {
    float origin MEANING("Value of a heavy line");
    float interval PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Rise from one line to the next, in decades on a logarithmic scale. 0 for no lines");
    float every PARAMETER(parameter_unit_one, 1.0F, INFINITY, "Lines from one heavy line to the next") USUAL(4.0F, 10.0F);
    packed_float2 widths PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Width of a line and of a heavy one") USUAL(0.0F, 4.0F);
    packed_float4 ink MEANING("Straight linear color");
} chart_isolines;

typedef struct chart_scaled {
    chart_frame frame;
    chart_lattice lattice;
    value_scale scale;
    chart_isolines lines;
    chart_edge edge;
    metal_table_texture ranks MEANING("Values in rising order, for a ranked scale");
    field_response colors MEANING("Straight linear color at each share of the scale. Its knots are bound beside this record");
    packed_float4 missing MEANING("Straight linear color of a cell without a value");
    packed_float4 hatch_ink MEANING("Straight linear color of the hatch over it");
    hatch_family hatch;
    packed_float2 tones MEANING("Light at tone 0 and at 1, multiplied into the color. Relief takes ambient light and 1, streaks a little below and above 1");
    float smoothing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a cell over which it runs into its neighbors. 1 reads the picture as a smooth field");
    float sizing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the area of a cell follows its value");
    field_lane value MEANING("Lane of the picture that holds the values");
    field_lane coverage MEANING("Lane that holds how much of a texel was measured. A picture of one channel reads 1 in w");
    field_lane weight MEANING("Lane the values are divided by");
    field_lane tone MEANING("Lane of the tones");
    uint32_t weighted PARAMETER(parameter_unit_one, 0U, 1U, "1 divides the values by their weight");
    shading_color_encoding encoding MEANING("Encoding of the target");
} chart_scaled;

typedef struct chart_cells {
    chart_column values MEANING("Numbers of the cells, row after row");
    uint32_t columns PARAMETER(parameter_unit_one, 1U, 0xFFFFFFFFU, "Cells in a row");
    uint32_t left MEANING("Column of the picture that takes the first cell, so a new column of a ring lands at its place");
    uint32_t top;
    uint32_t reserved;
} chart_cells;

// --- [BINS]

typedef enum __attribute__((enum_extensibility(closed))) chart_bins_role : uint32_t {
    chart_bins_role_bins MEANING("A chart_bin for each cell, row after row, then the counts by category. Marks read it to thin out where many meet"),
    chart_bins_role_tints MEANING("Straight linear color of each cell, the colors of its categories mixed by their counts"),
    chart_bins_role_picture MEANING("Number of each cell in x, the share it stands in for its marks in y, its rows in z")
} chart_bins_role;

typedef enum __attribute__((enum_extensibility(closed))) chart_statistic : uint32_t {
    chart_statistic_count,
    chart_statistic_sum,
    chart_statistic_mean,
    chart_statistic_least,
    chart_statistic_most
} chart_statistic;

typedef struct chart_bin {
    uint32_t count;
    float sum;
    uint32_t least MEANING("Least value, stored so that cleared memory holds none");
    uint32_t most;
} chart_bin;

typedef struct chart_binning {
    chart_lattice lattice;
    chart_column across;
    chart_column up;
    chart_column value MEANING("Number each row adds to its cell. A constant 1 only counts");
    chart_column category MEANING("Category of each row, counted from 0");
    uint32_t categories PARAMETER(parameter_unit_one, 0U, chart_most_categories, "Categories counted apart, 0 for none. Their counts lie behind the bins, cell after cell");
    chart_statistic statistic MEANING("What the picture of the cells holds");
} chart_binning;

typedef struct chart_crowding {
    packed_float2 handover PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Rows in a cell at which marks begin to give way to it, and at which they are gone. Marks stay where both are 0");
    float thinning PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Opacity a mark divides by for each neighbor in its cell") USUAL(0.0F, 1.0F);
} chart_crowding;

static_assert(sizeof(chart_cells) == 64U && alignof(chart_cells) == 8U);
static_assert(sizeof(chart_lattice) == 88U && alignof(chart_lattice) == 4U);
static_assert(sizeof(chart_isolines) == 36U && alignof(chart_isolines) == 4U);
static_assert(sizeof(chart_scaled) == 520U && alignof(chart_scaled) == 8U);
static_assert(__builtin_offsetof(chart_scaled, scale) == 188U && __builtin_offsetof(chart_scaled, edge) == 260U && __builtin_offsetof(chart_scaled, ranks) == 296U);
static_assert(__builtin_offsetof(chart_scaled, hatch) == 360U && __builtin_offsetof(chart_scaled, tones) == 476U && __builtin_offsetof(chart_scaled, encoding) == 512U);
static_assert(sizeof(chart_bin) == 16U && alignof(chart_bin) == 4U);
static_assert(sizeof(chart_binning) == 288U && alignof(chart_binning) == 8U && __builtin_offsetof(chart_binning, categories) == 280U);
static_assert(sizeof(chart_crowding) == 12U && alignof(chart_crowding) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

MEANING("Column and row of the cell nearest a place, where a cell is 1 across and 1 up")

static inline packed_float2 chart_lattice_cell(const chart_lattice lattice, const float across, const float up) {
    const float squeezed = 0.75F;
    const float below = SCALAR(floor)(up - 0.5F);
    const float above = below + 1.0F;
    const float below_shift = 0.5F * (below - 2.0F * SCALAR(floor)(0.5F * below));
    const float above_shift = 0.5F - below_shift;
    const packed_float2 lower = {SCALAR(floor)(across - below_shift), below};
    const packed_float2 upper = {SCALAR(floor)(across - above_shift), above};
    const float lower_across = across - lower.x - 0.5F - below_shift;
    const float upper_across = across - upper.x - 0.5F - above_shift;
    const float lower_up = up - below - 0.5F;
    const float upper_up = up - above - 0.5F;
    const bool lower_nearer = lower_across * lower_across + squeezed * lower_up * lower_up <= upper_across * upper_across + squeezed * upper_up * upper_up;
    const packed_float2 square = {SCALAR(floor)(across), SCALAR(floor)(up)};
    return lattice.cell == chart_cell_rectangular ? square : lower_nearer ? lower : upper;
}

MEANING("Number of the cell a pair of values falls into, counted row after row. 0xFFFFFFFF beside all cells")

static inline uint32_t chart_lattice_index(const chart_lattice lattice, const float across, const float up) {
    const float columns = lattice.columns;
    const float rows = lattice.rows;
    const packed_float2 cell = chart_lattice_cell(lattice, columns * value_scale_share(lattice.across, across), rows * value_scale_share(lattice.up, up));
    const bool inside = cell.x >= 0.0F && cell.x < columns && cell.y >= 0.0F && cell.y < rows;
    const uint32_t column = inside ? cell.x : 0.0F;
    const uint32_t row = inside ? cell.y : 0.0F;
    return inside ? row * lattice.columns + column : 0xFFFFFFFFU;
}

MEANING("Share by which a cell of so many rows stands in for its marks")

static inline float chart_handover_share(const chart_crowding crowding, const float rows) {
    const float start = crowding.handover.x;
    const float width = crowding.handover.y - start;
    const float share = width > 0.0F ? value_scale_clipped((rows - start) / width) : rows > start ? 1.0F : 0.0F;
    return crowding.handover.y > 0.0F ? share * share * (3.0F - 2.0F * share) : 0.0F;
}

#ifndef __METAL_VERSION__

// --- [LATTICES]

MEANING("Bytes the bins of all cells take, with their categories")

static inline size_t chart_bins_size(const chart_binning binning) {
    const size_t cells = binning.lattice.columns * (size_t)binning.lattice.rows;
    return cells * (sizeof(chart_bin) + binning.categories * sizeof(uint32_t));
}

typedef struct chart_run {
    value_scale scale;
    uint32_t count;
} chart_run;

MEANING("A picture stretched over a page, its first row at the top, colored without lines, gaps or relief")

static inline chart_scaled chart_scaled_over(const value_scale scale, const uint32_t columns, const uint32_t rows, const float width, const float height) {
    const value_scale across = value_scale_between(0.0F, (float)columns);
    const value_scale up = value_scale_between(0.0F, (float)rows);
    const chart_scaled scaled = {
        .frame = {.across = across, .up = up, .origin = {0.0F, 0.0F}, .extent = {width, height}, .sweep = 1.0F},
        .lattice = {.across = across, .up = up, .columns = columns, .rows = rows},
        .scale = scale,
        .lines = {.every = 1.0F},
        .tones = {1.0F, 1.0F},
        .coverage = field_lane_w
    };
    return scaled;
}

MEANING("Cells of about a wanted size along one scale, so many of which repeat together. That many divide a power of 2, so their edges stay at the same values while the chart pans, and "
        "when its origin moves by such a power")

static inline chart_run chart_run_over(const value_scale scale, const float extent, const float size, const float together) {
    const float low = value_scale_coordinate(scale, scale.lowest);
    const float high = value_scale_coordinate(scale, scale.highest);
    const float span = __builtin_fabsf(high - low);
    const float whole = __builtin_exp2f(__builtin_ceilf(__builtin_log2f(span) - 0x1p-10F));
    const float parts = __builtin_floorf(whole * __builtin_fabsf(extent) / (span * size * together) + 0.5F);
    const float step = whole / (together * __builtin_fmaxf(parts, 1.0F));
    const float beyond = together - 1.0F;
    const float first = (__builtin_floorf(__builtin_fminf(low, high) / (together * step)) - beyond) * together;
    const float last = __builtin_ceilf(__builtin_fmaxf(low, high) / step) + 2.0F * beyond;
    const float start = value_scale_at_coordinate(scale, (low < high ? first : last) * step);
    const float end = value_scale_at_coordinate(scale, (low < high ? last : first) * step);
    const chart_run run = {.scale = {start, end, start, 0.0F, scale.strength, start, 0.0F, 0.0F, scale.transfer}, .count = (uint32_t)(last - first)};
    return run;
}

MEANING("Cells laid over the whole of a rectangular frame, each about so many pixels wide")

static inline chart_lattice chart_lattice_over(const chart_frame frame, const float size, const chart_cell cell) {
    const float together = cell == chart_cell_hexagonal ? 2.0F : 1.0F;
    const chart_run across = chart_run_over(frame.across, frame.extent.x, size, together);
    const chart_run up = chart_run_over(frame.up, frame.extent.y, cell == chart_cell_hexagonal ? 0.8660254F * size : size, together);
    const chart_lattice lattice = {.across = across.scale, .up = up.scale, .columns = across.count, .rows = up.count, .cell = cell};
    return lattice;
}

// --- [PLANS]

typedef struct chart_scaled_drawing {
    chart_scaled scaled;
    uint32_t ranks MEANING("Values in the table of a ranked scale, which the plan makes from the picture. Read for no other scale") USUAL(64.0F, 1024.0F);
    uint32_t reserved;
    const field_knot* _Nullable knots MEANING("Knots its colors read rows of");
    size_t knot_count;
} chart_scaled_drawing;

static_assert(sizeof(chart_scaled_drawing) == 544U && alignof(chart_scaled_drawing) == 8U);

[[gnu::nothrow]] MEANING("Passes that color a picture of values on its scale") size_t
    chart_scaled_plan(const chart_scaled_drawing* _Nonnull drawing, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

typedef struct chart_bins_drawing {
    chart_binning binning;
    chart_crowding crowding;
    uint32_t rows;
    field_response colors MEANING("Straight linear color at the number of each category");
    const field_knot* _Nullable knots MEANING("Knots its colors read rows of");
    size_t knot_count;
} chart_bins_drawing;

static_assert(sizeof(chart_bins_drawing) == 344U && alignof(chart_bins_drawing) == 8U);

[[gnu::nothrow]] MEANING("Passes that sort rows into cells and state what each holds. The columns stay where they are, so the caller keeps their memory on the GPU") size_t
    chart_bins_plan(const chart_bins_drawing* _Nonnull drawing, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else
namespace charts {

// --- [TYPES] ---------------------------------------------------------------------------

struct Lattice {
    chart_lattice held;
    float2 counts;

    [[gnu::always_inline]] explicit Lattice(const chart_lattice lattice)
        : held(lattice), counts(float2(uint2(lattice.columns, lattice.rows))) {}

    [[gnu::always_inline]] auto place(const chart_frame frame, const float2 shares) const thread -> float2 {
        return counts * float2(value_scale_share_from(held.across, frame.across, shares.x), value_scale_share_from(held.up, frame.up, shares.y));
    }

    [[gnu::always_inline]] auto shares(const chart_frame frame, const float2 place) const thread -> float2 {
        const float2 share = place / counts;
        return float2(value_scale_share_from(frame.across, held.across, share.x), value_scale_share_from(frame.up, held.up, share.y));
    }

    auto cell(const float2 place) const thread -> int2 { return int2(float2(chart_lattice_cell(held, place.x, place.y))); }

    auto center(const int2 cell) const thread -> float2 { return float2(cell) + 0.5F + float2(held.cell == chart_cell_hexagonal ? 0.5F * float(cell.y & 1) : 0.0F, 0.0F); }

    auto contains(const int2 cell) const thread -> bool { return metal::all(cell >= 0 && cell < int2(int(held.columns), int(held.rows))); }

    auto index(const float2 place) const thread -> uint {
        const float2 near = metal::clamp(place, -2.0F, counts + 2.0F);
        const int2 at = cell(near);
        return present(place) && contains(at) ? uint(at.y) * held.columns + uint(at.x) : ~0U;
    }

    auto texel(const uint2 cell) const thread -> uint2 { return uint2((cell.x + held.first) % held.columns, cell.y); }

    [[gnu::always_inline]] auto contour(const chart_frame frame, const int2 at, const chart_edge edge, const float shown, const float2 point) const thread -> Shape_contour {
        const auto page = [&](const float2 place) {
            const float2 share = shares(frame, place);
            return float2(chart_frame_point(frame, share.x, share.y));
        };
        const auto rectangle = [&] {
            const float2 half_cell(0.5F * shown);
            const chart_interval interval{packed_float2(shares(frame, center(at) - half_cell)), packed_float2(shares(frame, center(at) + half_cell))};
            const Interval drawn = Interval::of(frame, interval, edge);
            const float2 local = drawn.local(point);
            const Shape_contour contour = drawn.contour(local);
            const metal::float2x2 step(drawn.local(point + float2(1.0F, 0.0F)) - local, drawn.local(point + float2(0.0F, 1.0F)) - local);
            return contour.turned(metal::transpose(step));
        };
        const auto hexagon = [&] {
            constexpr float inradius = 0.8660254F;
            const float2 middle = center(at);
            const float2 across = page(middle + float2(0.5F, 0.0F)) - page(middle - float2(0.5F, 0.0F));
            const float2 up = page(middle + float2(0.0F, 0.5F)) - page(middle - float2(0.0F, 0.5F));
            const float turn = wedge(across, up);
            const metal::float2x2 step = metal::float2x2(float2(2.0F * inradius * up.y, -1.5F * across.y), float2(-2.0F * inradius * up.x, 1.5F * across.x)) * (1.0F / turn);
            const float2 offset = step * (point - page(middle));
            const float reach = inradius * (shown - safe_div(float(edge.gap.x), metal::length(across)));
            const auto drawn = [=](const auto x, const auto y) {
                const auto beside = abs(x);
                return Shape_sample{max(beside, beside * 0.5F + abs(y) * inradius) - reach, 2.0F * reach};
            };
            return Shape_contour::of(drawn, offset).turned(metal::transpose(step));
        };
        return held.cell == chart_cell_hexagonal ? hexagon() : rectangle();
    }
};

struct Reading {
    float value;
    float coverage;

    static auto of(const float4 texel, const constant chart_scaled& lanes) -> Reading {
        const auto lane = [&](const field_lane named) { return named == field_lane_luminance ? luminance(texel.rgb) : texel[uint(named) & 3U]; };
        const float weight = lanes.weighted != 0U ? lane(lanes.weight) : 1.0F;
        return {weight != 0.0F ? lane(lanes.value) / weight : NAN, metal::saturate(lane(lanes.coverage))};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto isoline_ink(const chart_isolines lines, const value_scale scale, const float value, const float2 slope) -> float {
    constexpr float2 crowded(0.35F, 0.75F);
    const float steep = metal::length(slope);
    const float rise = value - value_scale_coordinate(scale, lines.origin);
    const auto drawn = [&](const float interval, const float width) {
        const float open = 1.0F - metal::smoothstep(crowded.x, crowded.y, steep / interval);
        const float away = shading::periodic_distance(rise / interval) * interval / steep;
        return open > 0.0F && width > 0.0F ? open * Shape_contour{away - 0.5F * width, slope / steep, width}.area() : 0.0F;
    };
    return lines.interval > 0.0F && steep > 0.0F ? metal::max(drawn(lines.interval, lines.widths.x), drawn(lines.interval * lines.every, lines.widths.y)) : 0.0F;
}

static inline auto bin_statistic(const chart_bin bin, const chart_statistic statistic) -> float {
    const auto measured = [&]() -> float {
        switch (statistic) {
        case chart_statistic_count:
            return float(bin.count);
        case chart_statistic_sum:
            return bin.sum;
        case chart_statistic_mean:
            return bin.sum / float(bin.count);
        case chart_statistic_least:
            return ordered_number(~bin.least);
        case chart_statistic_most:
            return ordered_number(bin.most);
        }
    };
    return bin.count > 0U ? measured() : NAN;
}

}
#endif
