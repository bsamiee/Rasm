#pragma once

#include <stddef.h>
#include <stdint.h>

#include "design.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "library.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_spacing_number {
    float value MEANING("As the design states it");
    float least MEANING("Least its control accepts");
    float most;
    shading_pattern_steps rate MEANING("Change of the steps and the angle for each unit of it");
} material_spacing_number;

typedef struct material_spacing_control {
    const char* place MEANING("Number that moves the pattern, as an edit takes it: formed[0].boards.size[1]");
    parameter_unit unit MEANING("Meters or radians");
    material_spacing_number number;
} material_spacing_control;

typedef struct material_spacing {
    const char* place MEANING("Record that lays the pattern: formed[0].boards");
    size_t node MEANING("Stage of the graph that holds it, counted from 0");
    shading_pattern_steps steps MEANING("As the design states them, with no tile");
    uint32_t pattern MEANING("Which of the patterns that record lays, counted from 0. With the place it names the same pattern after an edit");
    const material_spacing_control* _Nullable controls MEANING("Lengths and angles that move it");
    size_t control_count;
} material_spacing;

typedef struct material_tile {
    float width MEANING("Meters from left to right after which the material repeats, 0 for a side that ends");
    float height MEANING("Meters from top to bottom, 0 for a side that ends");
    float stretch MEANING("Most a pattern may change by to close it, as the domain of a bake states");
} material_tile;

typedef struct material_spacing_fit {
    packed_float2 spacing MEANING("Share the distances between its lines change by to close the tile, across and along them, below 0 for closer");
    packed_float2 lean MEANING("Radians those lines turn");
    float change MEANING("Both as the one share a stretch is compared with, under 0.0001 where the pattern closes as designed");
    shading_pattern_side_flags cuts MEANING("Sides where the tile cuts it, as no change within the stretch brings it round there");
} material_spacing_fit;

typedef struct material_tile_sizes {
    float shorter MEANING("Longest side up to the one asked for where every pattern closes, 0 for none");
    float longer MEANING("Shortest side from the one asked for on, 0 for none up to 64 times its length. Both are that side where every pattern closes already");
} material_tile_sizes;

typedef struct material_spacing_value {
    double value MEANING("In as few digits as close the pattern as well as the exact number does");
    float change MEANING("Share the pattern then still changes by, under 0.0001 where it closes as designed");
    uint32_t reserved;
} material_spacing_value;

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MATERIAL_SPACINGS_OPERATIONS(OPERATION) \
    OPERATION(program_spacings_read, \
        material_status, \
        (material_program * program, const material_spacing* _Nullable* _Nonnull spacings, size_t* count, const material_error* _Nullable* _Nullable error), \
        MEANING("Every regular pattern the stages lay, measured on the first call and kept with the program. It depends on no tile, so the operations below read it as often as a slider moves")) \
    OPERATION(spacing_fit_read, material_spacing_fit, (shading_pattern_steps steps, material_tile tile), MEANING("What a bake of that tile does to the pattern")) \
    OPERATION(spacings_across_read, \
        material_tile_sizes, \
        (const shading_pattern_steps* _Nullable patterns, size_t count, material_tile tile), \
        MEANING("Widths near the one asked for that every pattern closes. A stretch of 0 gives those where nothing changes")) \
    OPERATION(spacings_down_read, material_tile_sizes, (const shading_pattern_steps* _Nullable patterns, size_t count, material_tile tile), MEANING("Heights, as spacings_across_read")) \
    OPERATION(spacing_value_read, \
        material_spacing_value, \
        (shading_pattern_steps steps, material_spacing_number number, material_tile tile), \
        MEANING("Number nearest the stated one, within the limits of its control, that leaves the pattern the least to change. A tile of one side leaves the other out"))

MATERIAL_SPACINGS_OPERATIONS(MATERIAL_DECLARATION)

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
