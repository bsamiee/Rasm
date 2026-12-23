#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rhino_typeface {
    rhino_text family;
    rhino_text postscript_name;
    double line_space_scale;
    uint32_t managed_font_serial;
    uint32_t weight;
    uint32_t style;
    uint32_t stretch;
    bool underlined;
    bool strikeout;
    bool kerning;
    uint8_t reserved[5];
} rhino_typeface;

typedef enum rhino_text_layout : uint32_t { rhino_text_layout_shaped, rhino_text_layout_code_points } rhino_text_layout;

typedef struct rhino_text_mesh_parameters {
    double height;
    double tolerance;
    double line_space_scale;
    rhino_text_layout layout;
    uint32_t managed_font_serial;
    bool kerning;
    uint8_t reserved[7];
} rhino_text_mesh_parameters;

typedef struct rhino_glyph_mesh_metrics {
    double boundary_area;
    double triangle_area;
    uint32_t errors;
    uint32_t warnings;
} rhino_glyph_mesh_metrics;

typedef struct rhino_point2d {
    double x;
    double y;
} rhino_point2d;

typedef struct rhino_font_metrics {
    double ascent;
    double descent;
    double ascent_of_capital;
    double line_space;
    double glyph_scale;
    rhino_text substitute_name;
    int32_t units_per_em;
    uint32_t managed_font_serial;
    bool is_substituted;
    uint8_t reserved[7];
} rhino_font_metrics;

typedef struct rhino_linetype_shape {
    void* _Nullable geometry;
    double local_offset;
} rhino_linetype_shape;

typedef struct rhino_text_run {
    rhino_text text;
    rhino_text display;
    rhino_text font_family;
    rhino_text postscript_name;
    rhino_text stacked_top;
    rhino_text stacked_bottom;
    double text_height;
    double line_space_scale;
    double height_scale_factor;
    double stack_height_fraction;
    rhino_color color;
    uint32_t run_type;
    uint32_t stacked;
    uint32_t managed_font_serial;
    uint32_t font_weight;
    uint32_t font_style;
    uint32_t font_stretch;
    uint32_t stacked_separator;
    int32_t list_depth;
    int32_t list_item_number;
    bool underlined;
    bool strikeout;
    bool superscript;
    bool subscript;
    bool apply_kerning;
    bool list_ordered;
    bool has_color;
    bool has_font;
} rhino_text_run;

typedef struct rhino_angular_display {
    rhino_line lines[2];
    rhino_arc arcs[2];
    bool has_line[2];
    bool has_arc[2];
    uint8_t reserved[4];
} rhino_angular_display;

typedef struct rhino_text_corners {
    rhino_point corners[4];
} rhino_text_corners;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_text_mesh_create(const rhino_typeface* font, rhino_text text, double height, double tolerance, void* mesh, rhino_glyph_mesh_metrics* metrics);

[[gnu::nothrow]] rhino_status rhino_font_mesh_create(const void* font, rhino_text text, const rhino_text_mesh_parameters* parameters, void* mesh, rhino_glyph_mesh_metrics* metrics);

[[gnu::nothrow]] rhino_status rhino_missing_fonts_read(uint32_t document, uint32_t* missing, rhino_rows names);

[[gnu::nothrow]] rhino_status rhino_dimension_layer_read(uint32_t document, rhino_uuid* layer);

[[gnu::nothrow]] rhino_status rhino_dimension_layer_set(uint32_t document, rhino_uuid layer);

[[gnu::nothrow]] rhino_status rhino_font_metrics_read(const void* font, rhino_rows metrics);

[[gnu::nothrow]] rhino_status rhino_linetype_taper_set(void* linetype, const rhino_point2d* _Nullable points, size_t count);

[[gnu::nothrow]] rhino_status rhino_linetype_shapes_read(const void* linetype, rhino_rows shapes);

[[gnu::nothrow]] rhino_status rhino_linetype_shapes_read_owned(const void* linetype, rhino_owned_rows shapes);

[[gnu::nothrow]] rhino_status rhino_annotation_runs_read(const void* annotation, rhino_rows runs);

[[gnu::nothrow]] rhino_status rhino_annotation_runs_write(void* annotation, const rhino_text_run* _Nullable runs, size_t count);

[[gnu::nothrow]] rhino_status rhino_dim_angular_display_lines_read(const void* dimension, const void* style, double scale, rhino_angular_display* display);

[[gnu::nothrow]] rhino_status rhino_annotation_text_corners_read(const void* annotation, rhino_text_corners* corners);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
