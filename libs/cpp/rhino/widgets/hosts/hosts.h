#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/sdk.h"
#include "rhino/viewport/frames.h"
#include "rhino/widgets/lists.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DISPLAY_ATTRIBUTES]

typedef enum rhino_display_attribute_kind : uint32_t {
    rhino_display_attribute_kind_tinted,
    rhino_display_attribute_kind_color_fade,
    rhino_display_attribute_kind_dither_transparency,
    rhino_display_attribute_kind_diagonal_hatch,
    rhino_display_attribute_kind_edged,
    rhino_display_attribute_kind_outlined,
    rhino_display_attribute_kind_placed,
    rhino_display_attribute_kind_hidden,
    rhino_display_attribute_kind_wireframe,
    rhino_display_attribute_kind_shaded
} rhino_display_attribute_kind;

typedef enum __attribute__((flag_enum)) rhino_wireframe_lines : uint32_t {
    rhino_wireframe_lines_none = 0U,
    rhino_wireframe_lines_edges = 1U << 0U,
    rhino_wireframe_lines_boundary = 1U << 1U,
    rhino_wireframe_lines_nonmanifold = 1U << 2U,
    rhino_wireframe_lines_isocurves = 1U << 3U,
    rhino_wireframe_lines_mesh_wires = 1U << 4U,
    rhino_wireframe_lines_smooth_subd = 1U << 5U,
    rhino_wireframe_lines_tangent_edges = 1U << 6U,
    rhino_wireframe_lines_tangent_seams = 1U << 7U
} rhino_wireframe_lines;

typedef enum rhino_selection_scope : uint32_t {
    rhino_selection_scope_any,
    rhino_selection_scope_selected,
    rhino_selection_scope_selected_including_subobjects,
    rhino_selection_scope_unselected
} rhino_selection_scope;

typedef struct rhino_object_scope {
    const rhino_uuid* _Nullable objects;
    size_t count;
    rhino_object_type geometry;
    rhino_selection_scope selection;
} rhino_object_scope;

typedef struct rhino_color_fade {
    rhino_color toward;
    float amount;
} rhino_color_fade;

typedef struct rhino_diagonal_hatch {
    float strength;
    float width;
} rhino_diagonal_hatch;

typedef struct rhino_wireframe {
    rhino_color wire;
    int32_t width;
    float face_opacity;
    rhino_wireframe_lines lines;
    bool override_lines;
    uint8_t reserved[3];
} rhino_wireframe;

typedef union rhino_display_attribute_data {
    rhino_color color;
    rhino_color_fade fade;
    float dither;
    rhino_diagonal_hatch hatch;
    rhino_wireframe wireframe;
    rhino_xform pose;
    const ON_Material* _Nullable material;
} rhino_display_attribute_data;

typedef struct rhino_display_attribute {
    rhino_display_attribute_data data;
    rhino_display_attribute_kind kind;
    uint32_t reserved;
} rhino_display_attribute;

typedef struct rhino_object_display_attributes {
    rhino_object_scope scope;
    const rhino_display_attribute* _Nullable attributes;
    size_t attribute_count;
} rhino_object_display_attributes;

// --- [HOSTS]

typedef enum __attribute__((flag_enum)) rhino_conduit_flags : uint32_t {
    rhino_conduit_flags_none = 0U,
    rhino_conduit_flags_exclusive = 1U << 0U,
    rhino_conduit_flags_extents = 1U << 1U,
    rhino_conduit_flags_live_only = 1U << 2U
} rhino_conduit_flags;

typedef enum rhino_host_kind : uint32_t { rhino_host_kind_user_interface_object, rhino_host_kind_widget, rhino_host_kind_phantom, rhino_host_kind_grips, rhino_host_kind_conduit } rhino_host_kind;

typedef enum __attribute__((flag_enum)) rhino_host_flags : uint32_t { rhino_host_flags_none = 0U, rhino_host_flags_grips_deletable = 1U << 0U } rhino_host_flags;

typedef struct rhino_user_interface_object {
    rhino_uuid viewport;
    rhino_uuid owner;
    uint32_t document;
} rhino_user_interface_object;

typedef struct rhino_object_host {
    const rhino_uuid* _Nullable associated;
    rhino_archive attributes;
    size_t associated_count;
    uint32_t document;
    bool follows;
    uint8_t reserved[3];
} rhino_object_host;

typedef struct rhino_conduit {
    const rhino_uuid* _Nullable viewports;
    const rhino_object_display_attributes* _Nullable objects;
    const rhino_plane* _Nullable clipping;
    const rhino_interval* _Nullable depth;
    const rhino_view_side* _Nullable side;
    const ON_Light* _Nonnull const* _Nullable lights;
    size_t viewport_count;
    size_t object_count;
    size_t light_count;
    size_t clipping_count;
    uint32_t document;
    rhino_lighting_schema lighting;
    rhino_active_space space;
    rhino_conduit_flags flags;
} rhino_conduit;

typedef union rhino_host_data {
    rhino_user_interface_object user_interface_object;
    rhino_object_host widget;
    uint32_t phantom;
    rhino_object grips;
    rhino_conduit conduit;
} rhino_host_data;

typedef struct rhino_host {
    rhino_host_data data;
    const rhino_handle* _Nullable lists;
    size_t list_count;
    rhino_host_kind kind;
    rhino_host_flags flags;
} rhino_host;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_host_add(rhino_session* session, const rhino_host* host, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_host_split(rhino_session* session, rhino_handle host, const rhino_view_side* side);

[[gnu::nothrow]] rhino_status rhino_host_focus(rhino_session* session, uint32_t document);

[[gnu::nothrow]] rhino_status rhino_host_lists_read(rhino_session* session, rhino_object object, rhino_rows handles);

// --- [PANELS]

[[gnu::nothrow]] rhino_status rhino_panel_visible(uint32_t document, rhino_uuid panel, bool selected, bool* visible);

[[gnu::nothrow]] rhino_status rhino_panel_open(uint32_t document, rhino_uuid panel, bool selected);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
