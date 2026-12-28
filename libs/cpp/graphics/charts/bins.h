#pragma once

#include "columns.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "scaled.h"
#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { chart_most_categories = 256U };

// --- [TYPES] ---------------------------------------------------------------------------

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

static_assert(sizeof(chart_bin) == 16U && alignof(chart_bin) == 4U);
static_assert(sizeof(chart_binning) == 288U && alignof(chart_binning) == 8U && __builtin_offsetof(chart_binning, categories) == 280U);
static_assert(sizeof(chart_crowding) == 12U && alignof(chart_crowding) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Share by which a cell of so many rows stands in for its marks")

static inline float chart_handover_share(const chart_crowding crowding, const float rows) {
    const float start = crowding.handover.x;
    const float width = crowding.handover.y - start;
    const float share = width > 0.0F ? value_scale_clipped((rows - start) / width) : rows > start ? 1.0F : 0.0F;
    return crowding.handover.y > 0.0F ? share * share * (3.0F - 2.0F * share) : 0.0F;
}

#ifdef __METAL_VERSION__
namespace charts {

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
#else

MEANING("Bytes the bins of all cells take, with their categories")

static inline size_t chart_bins_size(const chart_binning binning) {
    const size_t cells = binning.lattice.columns * (size_t)binning.lattice.rows;
    return cells * (sizeof(chart_bin) + binning.categories * sizeof(uint32_t));
}

// --- [PLANS]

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
#endif
