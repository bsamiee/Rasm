#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/core/runtime.h"
#include "rhino/interactive/lists.h"

RASM_RHINO_BEGIN

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_overlay {
    rasm_rhino_uuid viewport;
    rasm_rhino_uuid owner;
    uint32_t document;
} rasm_rhino_overlay;

typedef struct rasm_rhino_object_host {
    const rasm_rhino_uuid* _Nullable associated;
    const void* _Nullable attributes;
    size_t associated_count;
    uint32_t document;
    bool follows;
    uint8_t reserved[3];
} rasm_rhino_object_host;

typedef enum rasm_rhino_look_kind : uint32_t {
    rasm_rhino_look_kind_tinted,
    rasm_rhino_look_kind_faded,
    rasm_rhino_look_kind_dithered,
    rasm_rhino_look_kind_hatched,
    rasm_rhino_look_kind_edged,
    rasm_rhino_look_kind_placed,
    rasm_rhino_look_kind_hidden,
} rasm_rhino_look_kind;

typedef enum rasm_rhino_selection_scope : uint32_t {
    rasm_rhino_selection_scope_any,
    rasm_rhino_selection_scope_selected,
    rasm_rhino_selection_scope_selected_including_subobjects,
    rasm_rhino_selection_scope_unselected,
} rasm_rhino_selection_scope;

typedef struct rasm_rhino_object_scope {
    const rasm_rhino_uuid* _Nullable objects;
    size_t count;
    rasm_rhino_object_type geometry;
    rasm_rhino_selection_scope selection;
} rasm_rhino_object_scope;

typedef struct rasm_rhino_look_fade {
    rasm_rhino_color toward;
    float amount;
} rasm_rhino_look_fade;

typedef struct rasm_rhino_look_hatch {
    float strength;
    float width;
} rasm_rhino_look_hatch;

typedef struct rasm_rhino_look_edges {
    rasm_rhino_color edge;
    rasm_rhino_color silhouette;
} rasm_rhino_look_edges;

typedef union rasm_rhino_look_data {
    rasm_rhino_color tint;
    rasm_rhino_look_fade fade;
    float dither;
    rasm_rhino_look_hatch hatch;
    rasm_rhino_look_edges edges;
    rasm_rhino_xform pose;
} rasm_rhino_look_data;

typedef struct rasm_rhino_look_effect {
    rasm_rhino_look_data data;
    rasm_rhino_look_kind kind;
    uint32_t reserved;
} rasm_rhino_look_effect;

typedef struct rasm_rhino_object_look {
    rasm_rhino_object_scope scope;
    const rasm_rhino_look_effect* _Nullable effects;
    size_t effect_count;
} rasm_rhino_object_look;

typedef enum __attribute__((flag_enum)) rasm_rhino_conduit_flags : uint32_t {
    rasm_rhino_conduit_flags_none = 0U,
    rasm_rhino_conduit_flags_exclusive = 1U << 0U,
    rasm_rhino_conduit_flags_extents = 1U << 1U,
} rasm_rhino_conduit_flags;

typedef struct rasm_rhino_conduit {
    const rasm_rhino_uuid* _Nullable viewports;
    const rasm_rhino_object_look* _Nullable looks;
    const rasm_rhino_plane* _Nullable clipping;
    const rasm_rhino_interval* _Nullable depth;
    const void* _Nullable lights;
    size_t viewport_count;
    size_t look_count;
    size_t clipping_count;
    uint32_t document;
    rasm_rhino_lighting_schema lighting;
    rasm_rhino_active_space space;
    rasm_rhino_conduit_flags flags;
} rasm_rhino_conduit;

typedef enum rasm_rhino_host_kind : uint32_t {
    rasm_rhino_host_kind_overlay,
    rasm_rhino_host_kind_widget,
    rasm_rhino_host_kind_phantom,
    rasm_rhino_host_kind_grips,
    rasm_rhino_host_kind_conduit,
} rasm_rhino_host_kind;

typedef union rasm_rhino_host_data {
    rasm_rhino_overlay overlay;
    rasm_rhino_object_host widget;
    uint32_t phantom;
    rasm_rhino_object grips;
    rasm_rhino_conduit conduit;
} rasm_rhino_host_data;

typedef struct rasm_rhino_host {
    rasm_rhino_host_data data;
    rasm_rhino_host_kind kind;
    uint32_t reserved;
} rasm_rhino_host;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_host_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_host* spec, rasm_rhino_handle* host);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_host_focus(rasm_rhino_session* session, uint32_t document);

RASM_RHINO_END
