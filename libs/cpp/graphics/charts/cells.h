#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/value_scale.h"

#include "frame.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/textures.h"
#include "graphics/vector/contours.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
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
    shading_value_scale across MEANING("Values at the first and last edge of the cells. The cells between them are even on this scale, whatever scale the chart draws them on");
    shading_value_scale up;
    uint32_t columns;
    uint32_t rows;
    uint32_t first MEANING("Column of the picture that holds the lowest cells. Columns run on from its last to its first, as in a ring");
    chart_cell cell;
    packed_float2 merged PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which each cell is still one with the other of its pair, across and up. It changes evenly while a chart zooms");
    float area PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Cells of the size asked for that one of these takes up. Counts and sums are divided by it, so a zoom keeps their colors. 0 for 1");
} chart_lattice;

typedef struct SUBJECT(form) chart_isolines {
    float origin MEANING("Value of a heavy line");
    float interval PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Rise from one line to the next, in decades on a logarithmic scale. 0 for no lines");
    float every PARAMETER(parameter_unit_one, 1.0F, INFINITY, "Lines from one heavy line to the next") USUAL(4.0F, 10.0F);
    packed_float2 widths PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Width of a line and of a heavy one") USUAL(0.0F, 4.0F);
    packed_float4 ink MEANING("Straight linear color");
    packed_float2 light MEANING("Toward the light on the page, right and down. Zero keeps the stated ink and width");
    float gap PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Least clear distance between illuminated lines");
    float minimum PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least share of the width in side light");
} chart_isolines;

typedef struct SUBJECT(form) chart_scaled {
    chart_frame frame;
    chart_lattice lattice;
    shading_value_scale scale;
    chart_isolines lines;
    chart_edge edge;
    shading_color_encoding encoding MEANING("Encoding of the target");
    shading_texture_table ranks MEANING("Values in rising order, for a ranked scale");
    field_response colors MEANING("Straight linear color at each share of the scale. Its knots are bound beside this record");
    packed_float4 missing MEANING("Straight linear color of a cell without a value");
    packed_float4 hatch_ink MEANING("Straight linear color of the hatch over it");
    packed_float2 tones MEANING("Light at tone 0 and at 1, multiplied into the color. Relief takes ambient light and 1, streaks a little below and above 1");
    float smoothing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a cell over which it runs into its neighbors. 1 reads the picture as a smooth field");
    float sizing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the area of a cell follows its value");
    field_lane value MEANING("Lane of the picture that holds the values");
    field_lane coverage MEANING("Lane that holds how much of a texel was measured. A picture of one channel reads 1 in w");
    field_lane weight MEANING("Lane the values are divided by");
    field_lane tone MEANING("Lane of the tones");
    uint32_t weighted PARAMETER(parameter_unit_one, 0U, 1U, "1 divides the values by their weight");
    shading_hatch_family hatch;
} chart_scaled;

typedef struct SUBJECT(form) chart_cells {
    chart_column values MEANING("Numbers of the cells, row after row");
    uint32_t columns PARAMETER(parameter_unit_one, 1U, 0xFFFFFFFFU, "Cells in a row");
    uint32_t left MEANING("Column of the picture that takes the first cell, so a new column of a ring lands at its place");
    uint32_t top;
    uint32_t reserved;
} chart_cells;

static_assert(sizeof(chart_lattice) == 100U && alignof(chart_lattice) == 4U);
static_assert(sizeof(chart_isolines) == 52U && alignof(chart_isolines) == 4U);
static_assert(alignof(chart_scaled) == 8U && __builtin_offsetof(chart_scaled, scale) == 200U && __builtin_offsetof(chart_scaled, ranks) == 328U);
static_assert(__builtin_offsetof(chart_scaled, tones) == 392U && __builtin_offsetof(chart_scaled, hatch) == 428U);
static_assert(sizeof(chart_cells) == 64U && alignof(chart_cells) == 8U);

#ifndef __METAL_VERSION__

typedef struct chart_run {
    shading_value_scale scale;
    uint32_t count;
    float merged;
    float share;
} chart_run;

typedef struct chart_scaled_drawing {
    chart_scaled scaled;
    uint32_t ranks MEANING("Values in the table of a ranked scale, which the plan makes from the picture. Read for no other scale") USUAL(64.0F, 1024.0F);
    uint32_t width MEANING("Columns in the underlying picture, including any outside the selection");
    const field_knot* _Nullable COUNTED_BY(knot_count) knots MEANING("Knots its colors read rows of");
    size_t knot_count;
} chart_scaled_drawing;

static_assert(sizeof(chart_scaled_drawing) == sizeof(chart_scaled) + 24U && alignof(chart_scaled_drawing) == 8U && __builtin_offsetof(chart_scaled_drawing, width) == sizeof(chart_scaled) + 4U);

#endif

// --- [BINS]

typedef enum __attribute__((enum_extensibility(closed))) chart_bins_role : uint32_t {
    chart_bins_role_bins MEANING("A chart_bin for each cell, row after row, then the counts by category. Marks read it to thin out where many meet"),
    chart_bins_role_tints MEANING("Straight linear color of each cell. Category counts weight opacity, and counts times opacity weight color. A cell with no visible category is clear"),
    chart_bins_role_picture MEANING("Number of each cell in x, the share it stands in for its marks in y, its rows in z"),
    chart_bins_role_knots MEANING("The field_knot rows of the colors of the categories, read where the tints are asked for")
} chart_bins_role;

typedef enum __attribute__((enum_extensibility(closed))) chart_statistic : uint32_t {
    chart_statistic_count MEANING("Rows in a cell of the size asked for"),
    chart_statistic_sum MEANING("Sum over a cell of that size"),
    chart_statistic_mean,
    chart_statistic_least,
    chart_statistic_most
} chart_statistic;

typedef struct chart_bin {
    uint32_t count;
    float sum MEANING("Left at 0, as the two below, by a binning that only counts");
    uint32_t least MEANING("Least value, stored so that cleared memory holds none");
    uint32_t most;
} chart_bin;

typedef struct SUBJECT(form) chart_crowding {
    packed_float2 handover PARAMETER(
        parameter_unit_one, 0.0F, INFINITY, "Rows in a cell of the size asked for at which marks begin to give way to it, and at which they are gone. Marks stay where both are 0");
    float thinning PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Opacity a mark divides by for each neighbor in its cell") USUAL(0.0F, 1.0F);
} chart_crowding;

typedef struct SUBJECT(form) chart_binning {
    chart_rows rows;
    chart_column value MEANING("Number each row adds to its cell. A constant 1 only counts");
    chart_channel category MEANING("Category of each row, counted from 0, and a knot for the color of each. Their counts lie behind the bins, cell after cell. No knots count none apart");
    chart_lattice lattice;
    chart_crowding crowding;
    chart_statistic statistic MEANING("What the picture of the cells holds");
} chart_binning;

static_assert(sizeof(chart_bin) == 16U && alignof(chart_bin) == 4U);
static_assert(sizeof(chart_crowding) == 12U && alignof(chart_crowding) == 4U);
static_assert(sizeof(chart_binning) == 936U && alignof(chart_binning) == 8U && __builtin_offsetof(chart_binning, lattice) == 816U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

MEANING("Column and row of the cell nearest a place, where a cell is 1 across and 1 up") MEMBER(chart_lattice, cell(self:across:up:)) static inline packed_float2 chart_lattice_cell(
    const chart_lattice lattice, const float across, const float up) {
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

MEANING("Number of the cell a pair of values falls into, counted row after row. 0xFFFFFFFF beside all cells") MEMBER(chart_lattice, index(self:across:up:)) static inline uint32_t chart_lattice_index(
    const chart_lattice lattice, const float across, const float up) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const float columns = STATIC_CAST(float, lattice.columns);
    const float rows = STATIC_CAST(float, lattice.rows);
    const packed_float2 cell = chart_lattice_cell(lattice, columns * chart_value_share(lattice.across, across), rows * chart_value_share(lattice.up, up));
    const bool inside = lattice.columns <= 0xFFFFU && lattice.rows <= 0xFFFFU && cell.x >= 0.0F && cell.x < columns && cell.y >= 0.0F && cell.y < rows;
    return inside ? STATIC_CAST(uint32_t, cell.y) * lattice.columns + STATIC_CAST(uint32_t, cell.x) : 0xFFFFFFFFU;
}

#ifdef __METAL_VERSION__
#define CHART_BINS const device chart_bin* const
#else
#define CHART_BINS const chart_bin* _Nonnull COUNTED_BY(count) const __attribute__((noescape))
#endif

#ifndef __METAL_VERSION__
#pragma clang unsafe_buffer_usage begin
#endif

MEANING("Rows in a cell of the size asked for around one cell, mixed with those of the cells it is still one with") MEMBER(chart_lattice, rows(self:in:count:cell:)) static inline float chart_lattice_counted(
    const chart_lattice lattice, CHART_BINS bins, const size_t count, const uint32_t cell) {
    const size_t cells = STATIC_CAST(size_t, lattice.columns) * lattice.rows;
    const bool inside = cell < cells && cells <= count && cells <= 0xFFFFFFFFU;
    const uint32_t column = inside ? cell % lattice.columns : 0U;
    const uint32_t row = inside ? cell / lattice.columns : 0U;
    const uint32_t beside = (column ^ 1U) < lattice.columns ? column ^ 1U : column;
    const uint32_t above = (row ^ 1U) < lattice.rows ? row ^ 1U : row;
    const size_t upper = STATIC_CAST(size_t, above) * lattice.columns;
    const float own = inside ? STATIC_CAST(float, bins[cell].count) : 0.0F;
    const float across = inside ? STATIC_CAST(float, bins[row * lattice.columns + beside].count) : 0.0F;
    const float up = inside ? STATIC_CAST(float, bins[upper + column].count) : 0.0F;
    const float both = inside ? STATIC_CAST(float, bins[upper + beside].count) : 0.0F;
    const float held = own + 0.5F * lattice.merged.x * (across - own);
    const float next = up + 0.5F * lattice.merged.x * (both - up);
    const float rows = held + 0.5F * lattice.merged.y * (next - held);
    return lattice.area > 0.0F ? rows / lattice.area : rows;
}

#ifndef __METAL_VERSION__
#pragma clang unsafe_buffer_usage end
#endif

MEANING("Rows in a cell of the size asked for around a pair of values, 0 beside all cells")
MEMBER(chart_lattice, rows(self:in:count:across:up:)) static inline float chart_lattice_rows(const chart_lattice lattice, CHART_BINS bins, const size_t count, const float across, const float up) {
    return chart_lattice_counted(lattice, bins, count, chart_lattice_index(lattice, across, up));
}

#undef CHART_BINS

MEANING("Share by which a cell of so many rows stands in for its marks")
MEMBER(chart_crowding, share(self:ofRows:)) static inline float chart_handover_share(const chart_crowding crowding, const float rows) {
    const float start = crowding.handover.x;
    const float width = crowding.handover.y - start;
    const float share = width > 0.0F ? shading_value_scale_clipped((rows - start) / width) : rows > start ? 1.0F : 0.0F;
    return crowding.handover.y > 0.0F ? share * share * (3.0F - 2.0F * share) : 0.0F;
}

// --- [CONTOURS]

MEMBER(chart_lattice, shares(self:on:across:up:)) METAL_INLINE packed_float2 chart_lattice_shares(const chart_lattice lattice, const chart_frame frame, const float across, const float up) {
    const packed_float2 shares = {
        shading_value_scale_share_from(frame.across, lattice.across, across / STATIC_CAST(float, lattice.columns)),
        shading_value_scale_share_from(frame.up, lattice.up, up / STATIC_CAST(float, lattice.rows))
    };
    return shares;
}

MEMBER(chart_lattice, point(self:on:across:up:)) METAL_INLINE packed_float2 chart_lattice_point(const chart_lattice lattice, const chart_frame frame, const float across, const float up) {
    const packed_float2 shares = chart_lattice_shares(lattice, frame, across, up);
    return chart_frame_point(frame, shares.x, shares.y);
}

MEANING("Edge of a hexagonal cell about a place among the cells, from a point of the page")
MEMBER(chart_lattice, hexagon(self:on:right:down:across:up:shown:gap:)) METAL_INLINE chart_contour chart_hexagon_edge(
    const chart_lattice lattice, const chart_frame frame, const float right, const float down, const float across, const float up, const float shown, const float gap) {
    const float inner = 0.8660254F;
    const packed_float2 middle = chart_lattice_point(lattice, frame, across, up);
    const packed_float2 start = chart_lattice_point(lattice, frame, across - 0.5F, up);
    const packed_float2 end = chart_lattice_point(lattice, frame, across + 0.5F, up);
    const packed_float2 low = chart_lattice_point(lattice, frame, across, up - 0.5F);
    const packed_float2 high = chart_lattice_point(lattice, frame, across, up + 0.5F);
    const packed_float2 way = {end.x - start.x, end.y - start.y};
    const packed_float2 rise = {high.x - low.x, high.y - low.y};
    const float turn = 1.0F / (way.x * rise.y - way.y * rise.x);
    const packed_float2 along = {2.0F * inner * rise.y * turn, -2.0F * inner * rise.x * turn};
    const packed_float2 upward = {-1.5F * way.y * turn, 1.5F * way.x * turn};
    const float x = along.x * (right - middle.x) + along.y * (down - middle.y);
    const float y = upward.x * (right - middle.x) + upward.y * (down - middle.y);
    const float reach = inner * (shown - gap / SCALAR(sqrt)(way.x * way.x + way.y * way.y));
    const float side = SCALAR(fabs)(x);
    const float slanted = 0.5F * side + inner * SCALAR(fabs)(y);
    const float beside = (x < 0.0F ? -1.0F : 1.0F) * (side > slanted ? 1.0F : 0.5F);
    const float above = (y < 0.0F ? -1.0F : 1.0F) * (side > slanted ? 0.0F : inner);
    const packed_float2 slope = {beside * along.x + above * upward.x, beside * along.y + above * upward.y};
    const float unit = 1.0F / SCALAR(sqrt)(slope.x * slope.x + slope.y * slope.y);
    const chart_contour contour = {unit * (SCALAR(fmax)(side, slanted) - reach), {unit * slope.x, unit * slope.y}, 2.0F * unit * reach};
    return contour;
}

MEANING("Edge of a cell drawn with a share of its side, from a point of the page")
MEMBER(chart_lattice, contour(self:on:right:down:column:row:shown:edge:)) METAL_INLINE chart_contour chart_lattice_edge(
    const chart_lattice lattice, const chart_frame frame, const float right, const float down, const float column, const float row, const float shown, const chart_edge edge) {
    const bool hexagonal = lattice.cell == chart_cell_hexagonal;
    const float shifted = hexagonal ? 0.5F * (row - 2.0F * SCALAR(floor)(0.5F * row)) : 0.0F;
    const float across = column + 0.5F + shifted;
    const float up = row + 0.5F;
    const float reach = 0.5F * shown;
    const chart_interval interval = {chart_lattice_shares(lattice, frame, across - reach, up - reach), chart_lattice_shares(lattice, frame, across + reach, up + reach)};
    return hexagonal ? chart_hexagon_edge(lattice, frame, right, down, across, up, shown, edge.gap.x) : chart_sector_edge(chart_sector_over(frame, interval, edge), right, down);
}

MEANING("Page from a point to the edge of a cell, below 0 inside. Shown is the side it is drawn with, 1 for all of it")
MEMBER(chart_lattice, distance(self:on:right:down:column:row:shown:edge:)) METAL_INLINE float
chart_lattice_distance(const chart_lattice lattice, const chart_frame frame, const float right, const float down, const uint32_t column, const uint32_t row, const float shown, const chart_edge edge) {
    return chart_lattice_edge(lattice, frame, right, down, STATIC_CAST(float, column), STATIC_CAST(float, row), shown, edge).distance;
}

#ifndef __METAL_VERSION__

// --- [LATTICES]

MEANING("A picture stretched over a page, its first row at the top, colored without lines, gaps or relief") MEMBER(chart_scaled, init(_:columns:rows:width:height:)) static inline chart_scaled
chart_scaled_over(const shading_value_scale scale, const uint32_t columns, const uint32_t rows, const float width, const float height) {
    const shading_value_scale across = shading_value_scale_between(0.0F, STATIC_CAST(float, columns));
    const shading_value_scale up = shading_value_scale_between(0.0F, STATIC_CAST(float, rows));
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

MEANING("Cells along one scale, from half a wanted size to all of it. Their edges lie at whole numbers of a power of 2, so they keep their values while a chart pans and zooms, and when its origin "
        "moves by such a power. Where a zoom doubles them, square cells have become one with their pair before, and hexagons change at once. A scale of one value lies inside a cell as wide as that "
        "value asks. The count is 0 where nothing can be laid, and UINT32_MAX for more cells than a number counts") MEMBER(chart_run, init(over:length:size:cell:)) static inline chart_run
chart_run_over(const shading_value_scale scale, const float length, const float size, const chart_cell cell) {
    const bool square = cell == chart_cell_rectangular;
    const float low = shading_value_scale_coordinate(scale, scale.lowest);
    const float high = shading_value_scale_coordinate(scale, scale.highest);
    const float held = __builtin_fabsf(low);
    const bool spread = low < high || low > high;
    const float span = spread ? __builtin_fabsf(high - low) : held >= __FLT_MIN__ ? held : 1.0F;
    const bool stated = size > 0.0F && length > 0.0F && __builtin_isfinite(low) && __builtin_isfinite(high) && __builtin_isfinite(span);
    const float level = stated ? __builtin_log2f(span) + __builtin_log2f(size) - __builtin_log2f(length) : 0.0F;
    const float whole = __builtin_floorf(level + 0x1p-10F);
    const float risen = shading_value_scale_clipped(level - whole);
    const float joined = shading_value_scale_clipped(2.0F * risen - 0.5F);
    const float pair = 2.0F * __builtin_exp2f(whole);
    const float beyond = square && spread ? 0.0F : 1.0F;
    const float first = __builtin_floorf(__builtin_fminf(low, high) / pair) - beyond;
    const float last = __builtin_ceilf(__builtin_fmaxf(low, high) / pair) + beyond;
    const float start = shading_value_scale_at_coordinate(scale, (low < high ? first : last) * pair);
    const float end = shading_value_scale_at_coordinate(scale, (low < high ? last : first) * pair);
    const bool drawn = stated && pair > 0.0F && __builtin_isfinite(pair) && __builtin_isfinite(start) && __builtin_isfinite(end) && (start < end || start > end);
    const chart_run run = {
        .scale = {start, end, start, 0.0F, scale.strength, start, 0.0F, 0.0F, scale.transfer},
        .count = !drawn                   ? 0U
                 : last - first < 0x1p31F ? 2U * STATIC_CAST(uint32_t, last - first)
                                          : UINT32_MAX,
        .merged = square ? joined * joined * (3.0F - 2.0F * joined) : 0.0F,
        .share = __builtin_exp2f(-risen)
    };
    return run;
}

MEANING("Cells laid over the whole of a frame, none wider than a size on its page") MEMBER(chart_lattice, init(over:size:cell:)) static inline chart_lattice chart_lattice_over(
    const chart_frame frame, const float size, const chart_cell cell) {
    const packed_float2 lengths = chart_frame_lengths(frame);
    const chart_run across = chart_run_over(frame.across, lengths.x, size, cell);
    const chart_run up = chart_run_over(frame.up, lengths.y, cell == chart_cell_hexagonal ? 0.8660254F * size : size, cell);
    const chart_lattice lattice = {
        .across = across.scale, .up = up.scale, .columns = across.count, .rows = up.count, .cell = cell, .merged = {across.merged, up.merged}, .area = across.share * up.share
    };
    return lattice;
}

MEANING("The cells a person sees between two sizes, each pair that is more one than two as one, for reading what a cell holds") PROPERTY(chart_lattice, seen) static inline chart_lattice
chart_lattice_seen(const chart_lattice lattice) {
    const chart_lattice seen = {
        .across = lattice.across,
        .up = lattice.up,
        .columns = lattice.merged.x >= 0.5F ? lattice.columns - lattice.columns / 2U : lattice.columns,
        .rows = lattice.merged.y >= 0.5F ? lattice.rows - lattice.rows / 2U : lattice.rows,
        .first = lattice.first,
        .cell = lattice.cell
    };
    return seen;
}

MEANING("Bytes of the bins and their categories, 0 for a lattice too large to plan") PROPERTY(chart_binning, size) static inline size_t chart_bins_size(const chart_binning binning) {
    const bool valid = binning.lattice.columns <= UINT16_MAX && binning.lattice.rows <= UINT16_MAX && binning.category.knots <= chart_most_categories;
    return valid ? STATIC_CAST(size_t, binning.lattice.columns) * STATIC_CAST(size_t, binning.lattice.rows) * (sizeof(chart_bin) + STATIC_CAST(size_t, binning.category.knots) * sizeof(uint32_t)) : 0U;
}

// --- [PLANS]

[[gnu::nothrow]] MEANING("Passes that color a picture of values on its scale") size_t chart_scaled_plan(
    const chart_scaled_drawing* _Nonnull drawing, SCHEDULING_OUTPUT);

[[gnu::nothrow]] MEANING("Passes that sort rows into cells and state what each holds. The columns stay where they are, so the caller keeps their memory on the GPU") size_t chart_bins_plan(
    const chart_binning* _Nonnull binning, SCHEDULING_OUTPUT);

#ifdef __cplusplus
}
#endif
#else

namespace graphics::charts {

// --- [TYPES] ---------------------------------------------------------------------------

struct Lattice {
    chart_lattice held;
    float2 counts;

    explicit Lattice(const chart_lattice lattice)
        : held(lattice), counts(float2(uint2(lattice.columns, lattice.rows))) {}

    auto place(const chart_frame frame, const float2 shares) const thread -> float2 {
#pragma METAL fp math_mode(safe)
        return present(shares) ? counts * float2(shading_value_scale_share_from(held.across, frame.across, shares.x), shading_value_scale_share_from(held.up, frame.up, shares.y)) : float2(NAN);
    }

    auto cell(const float2 place) const thread -> int2 {
#pragma METAL fp math_mode(safe)
        const float2 near = metal::clamp(place, -2.0F, counts + 2.0F);
        return present(place) ? int2(float2(chart_lattice_cell(held, near.x, near.y))) : int2(-1);
    }

    auto contains(const int2 cell) const thread -> bool { return metal::all(cell >= 0 && cell < int2(int(held.columns), int(held.rows))); }

    auto index(const float2 place) const thread -> uint {
        const int2 at = cell(place);
        return contains(at) ? uint(at.y) * held.columns + uint(at.x) : ~0U;
    }

    auto texel(const uint2 cell, const uint width) const thread -> uint2 {
        const uint remaining = width - held.first;
        return uint2(cell.x < remaining ? held.first + cell.x : cell.x - remaining, cell.y);
    }

    auto coverage(const thread chart_frame& frame, const float2 point, const int2 at, const float shown, const thread chart_edge& edge) const thread -> float {
        const chart_contour contour = chart_lattice_edge(held, frame, point.x, point.y, float(at.x), float(at.y), shown, edge);
        return Shape_contour{contour.distance, float2(contour.slope), contour.width}.area();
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

static inline auto isoline_ink(const chart_isolines lines, const shading_value_scale scale, const float value, const float2 slope) -> float4 {
    constexpr float2 crowded(0.35F, 0.75F);
    const float steep = metal::length(slope);
    const float rise = shading_value_scale_coordinate(scale, value) - shading_value_scale_coordinate(scale, lines.origin);
    const bool lit = metal::any(float2(lines.light) != 0.0F);
    const float2 pen = lit ? vector_contour_light(slope, float2(lines.light), lines.minimum) : float2(1.0F);
    const float room = lit ? 0.5F * (safe_div(lines.interval, steep) - lines.gap) : INFINITY;
    const auto drawn = [&](const float interval, const float stated) {
        const float width = metal::min(stated * pen.x, room);
        const float open = 1.0F - metal::smoothstep(crowded.x, crowded.y, steep / interval);
        const float away = periodic_distance(rise / interval) * interval / steep;
        return open > 0.0F && width > 0.0F ? open * Shape_contour{away - 0.5F * width, slope / steep, width}.area() : 0.0F;
    };
    const float area = lines.interval > 0.0F && steep > 0.0F ? metal::max(drawn(lines.interval, lines.widths.x), drawn(lines.interval * lines.every, lines.widths.y)) : 0.0F;
    const float3 color = lit ? float3(pen.y) : float4(lines.ink).rgb;
    return float4(color, lines.ink.w * area);
}

template <typename Read, typename Join>
static inline auto merged(const chart_lattice lattice, const uint2 cell, const Read read, const Join join) {
    const float2 share(lattice.merged);
    const uint2 partner = cell ^ 1U;
    const auto across = [&](const uint row) {
        const auto own = read(uint2(cell.x, row));
        return share.x > 0.0F && partner.x < lattice.columns ? join(own, read(uint2(partner.x, row)), share.x) : own;
    };
    const auto own = across(cell.y);
    return share.y > 0.0F && partner.y < lattice.rows ? join(own, across(partner.y), share.y) : own;
}

}

#endif
