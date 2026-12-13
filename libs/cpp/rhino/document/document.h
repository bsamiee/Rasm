#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/core/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef uint32_t rasm_rhino_pick_style;

typedef uint32_t rasm_rhino_pick_mode;

typedef uint32_t rasm_rhino_object_type;

typedef enum __attribute__((flag_enum)) rasm_rhino_pick_flags : uint32_t {
    rasm_rhino_pick_flags_none = 0U,
    rasm_rhino_pick_flags_sub_object_selection = 1U << 0U,
    rasm_rhino_pick_flags_pick_groups = 1U << 1U,
    rasm_rhino_pick_flags_ignore_selection = 1U << 2U,
    rasm_rhino_pick_flags_ignore_layer_locking = 1U << 3U,
    rasm_rhino_pick_flags_ignore_layer_visibility = 1U << 4U,
} rasm_rhino_pick_flags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_pick_filter_event {
    uint32_t* accepted;
    uint32_t object;
    rasm_rhino_object_type object_type;
    uint32_t view;
    rasm_rhino_pick_style style;
    rasm_rhino_pick_mode mode;
    rasm_rhino_pick_flags flags;
} rasm_rhino_pick_filter_event;

typedef struct rasm_rhino_pick_filter {
    uint32_t attributes;
    rasm_rhino_object_type types;
    const rasm_rhino_uuid* _Nullable ids;
    size_t id_count;
    const rasm_rhino_pick_style* _Nullable styles;
    size_t style_count;
} rasm_rhino_pick_filter;

typedef struct rasm_rhino_pick_filter_callbacks {
    rasm_rhino_status (*_Nullable on)(void* _Nullable context, const rasm_rhino_pick_filter_event* event);
    void (*_Nullable released)(void* _Nullable context);
    void* _Nullable context;
} rasm_rhino_pick_filter_callbacks;

typedef enum rasm_rhino_write_destination : uint32_t {
    rasm_rhino_write_destination_document,
    rasm_rhino_write_destination_export,
    rasm_rhino_write_destination_template,
    rasm_rhino_write_destination_clipboard,
} rasm_rhino_write_destination;

typedef enum rasm_rhino_write_state : uint32_t {
    rasm_rhino_write_state_idle,
    rasm_rhino_write_state_writing,
    rasm_rhino_write_state_succeeded,
    rasm_rhino_write_state_failed,
} rasm_rhino_write_state;

typedef struct rasm_rhino_document_write {
    rasm_rhino_write_destination destination;
    rasm_rhino_write_state state;
    rasm_rhino_uuid file_type;
    uint32_t file_type_index;
    uint32_t failure;
    uint8_t autosave;
    uint8_t selected;
    uint8_t batch;
    uint8_t reserved;
} rasm_rhino_document_write;

typedef struct rasm_rhino_document_written {
    rasm_rhino_document_write facts;
    uint8_t accepted;
    uint8_t reserved[3];
} rasm_rhino_document_written;

typedef struct rasm_rhino_layer_look {
    rasm_rhino_color color;
    int32_t linetype_index;
    uint8_t visible;
    uint8_t reserved[3];
} rasm_rhino_layer_look;

typedef struct rasm_rhino_linked_layer {
    rasm_rhino_uuid id;
    rasm_rhino_layer_look authored;
    rasm_rhino_layer_look current;
} rasm_rhino_linked_layer;

typedef struct rasm_rhino_override {
    rasm_rhino_uuid object_id;
    rasm_rhino_uuid viewport;
    rasm_rhino_uuid material;
} rasm_rhino_override;

typedef enum rasm_rhino_decal_operation : uint32_t {
    rasm_rhino_decal_operation_update,
    rasm_rhino_decal_operation_transform,
    rasm_rhino_decal_operation_show,
    rasm_rhino_decal_operation_order,
    rasm_rhino_decal_operation_remove,
    rasm_rhino_decal_operation_cull,
} rasm_rhino_decal_operation;

typedef struct rasm_rhino_decal_edit {
    rasm_rhino_decal_operation operation;
    uint32_t crc;
    rasm_rhino_xform transform;
    const void* _Nullable decal;
    int32_t position;
    uint8_t visible;
    uint8_t reserved[3];
} rasm_rhino_decal_edit;

typedef struct rasm_rhino_decal_state {
    uint32_t crc;
    rasm_rhino_uuid asset;
    uint8_t visible;
    uint8_t reserved[3];
} rasm_rhino_decal_state;

typedef struct rasm_rhino_document_text {
    const uint16_t* _Nullable units;
    size_t count;
} rasm_rhino_document_text;

typedef struct rasm_rhino_mode_row {
    rasm_rhino_document_text section;
    rasm_rhino_document_text key;
    rasm_rhino_document_text value;
} rasm_rhino_mode_row;

typedef enum rasm_rhino_snapshot_operation : uint32_t {
    rasm_rhino_snapshot_operation_save,
    rasm_rhino_snapshot_operation_restore,
    rasm_rhino_snapshot_operation_rename,
    rasm_rhino_snapshot_operation_delete,
    rasm_rhino_snapshot_operation_user_text,
    rasm_rhino_snapshot_operation_client_enabled,
    rasm_rhino_snapshot_operation_client_partial,
} rasm_rhino_snapshot_operation;

typedef struct rasm_rhino_snapshot_change {
    const void* name;
    const void* _Nullable key;
    const void* _Nullable value;
    const rasm_rhino_uuid* _Nullable clients;
    size_t client_count;
    rasm_rhino_uuid client;
    rasm_rhino_snapshot_operation operation;
    uint8_t selected_clients;
    uint8_t animate;
    uint8_t warn_unsaved;
    uint8_t enabled;
} rasm_rhino_snapshot_change;

typedef struct rasm_rhino_snapshot_client {
    rasm_rhino_uuid id;
    rasm_rhino_document_text name;
    rasm_rhino_document_text category;
    uint8_t enabled;
    uint8_t partial;
    uint8_t reserved[6];
} rasm_rhino_snapshot_client;

typedef struct rasm_rhino_snapshot_thumbnail {
    const uint32_t* _Nullable pixels;
    int32_t width;
    int32_t height;
} rasm_rhino_snapshot_thumbnail;

typedef struct rasm_rhino_snapshot_text {
    rasm_rhino_document_text key;
    rasm_rhino_document_text value;
} rasm_rhino_snapshot_text;

typedef enum rasm_rhino_history_value : uint32_t {
    rasm_rhino_history_value_geometry,
    rasm_rhino_history_value_geometries,
    rasm_rhino_history_value_transforms,
    rasm_rhino_history_value_bools,
    rasm_rhino_history_value_points,
    rasm_rhino_history_value_vectors,
    rasm_rhino_history_value_colors,
    rasm_rhino_history_value_strings,
} rasm_rhino_history_value;

typedef struct rasm_rhino_history_input {
    rasm_rhino_history_value kind;
    int32_t slot;
    const void* _Nullable elements;
    size_t count;
} rasm_rhino_history_input;

typedef struct rasm_rhino_glyph_mesh_metrics {
    double boundary_area;
    double triangle_area;
    uint32_t errors;
    uint32_t warnings;
} rasm_rhino_glyph_mesh_metrics;

typedef struct rasm_rhino_undo_cull {
    size_t remaining_bytes;
    int32_t records_removed;
    uint32_t reserved;
} rasm_rhino_undo_cull;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_input_pick_filter_register(
    rasm_rhino_session* session, const rasm_rhino_pick_filter* description, rasm_rhino_pick_filter_callbacks callbacks, rasm_rhino_handle* filter);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_write_read(uint32_t document, void* path, void* reason, rasm_rhino_document_write* write);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_file_write(uint32_t document, const void* target, const void* options, void* path, void* reason, rasm_rhino_document_written* result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_linked_layers_read(uint32_t document,
    rasm_rhino_uuid definition,
    const rasm_rhino_uuid* _Nullable nested,
    size_t count,
    void* context,
    void (*receive)(void* context, const rasm_rhino_linked_layer* _Nullable rows, size_t count));

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_block_keep(uint32_t document, rasm_rhino_uuid definition, const void* _Nullable name);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_undo_cull(uint32_t document, uint32_t minimum, size_t budget, rasm_rhino_undo_cull* result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_overrides_read(
    uint32_t document, const rasm_rhino_uuid* _Nullable ids, size_t count, void* context, void (*receive)(void* context, const rasm_rhino_override* _Nullable rows, size_t count));

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_override_write(void* staged, rasm_rhino_uuid viewport, rasm_rhino_uuid mode);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_attributes_edit(void* staged, const rasm_rhino_decal_edit* edit, uint32_t* crc);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_decals_read(const void* attributes, void* context, void (*receive)(void* context, const rasm_rhino_decal_state* _Nullable rows, size_t count));

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_display_mode_rows_read(
    const void* description, uint8_t factory, void* context, void (*receive)(void* context, const rasm_rhino_mode_row* _Nullable rows, size_t count));

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_display_mode_rows_write(void* description, const rasm_rhino_mode_row* _Nullable rows, size_t count);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_display_mode_identity(void* description, rasm_rhino_uuid id, uint8_t persistent);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_display_mode_pipeline(const void* description, rasm_rhino_uuid* pipeline);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_display_mode_reset_pipelines(uint32_t document);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_snapshot_change(uint32_t document, const rasm_rhino_snapshot_change* change);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_snapshot_camera_read(uint32_t document, const void* name, void* viewport);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_snapshot_clients_read(
    uint32_t document, const void* name, void* context, void (*receive)(void* context, const rasm_rhino_snapshot_client* _Nullable rows, size_t count));

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_snapshot_thumbnail_read(
    uint32_t document, const void* name, int32_t width, int32_t height, void* context, void (*receive)(void* context, const rasm_rhino_snapshot_thumbnail* image));

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_snapshot_text_read(
    uint32_t document, const void* name, void* context, void (*receive)(void* context, const rasm_rhino_snapshot_text* _Nullable rows, size_t count));

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_snapshot_hold(rasm_rhino_session* session, uint32_t document, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_snapshot_hold_restore(rasm_rhino_session* session, rasm_rhino_handle handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_history_inputs_read(
    const void* record, rasm_rhino_history_value kind, int32_t slot, void* context, void (*receive)(void* context, const rasm_rhino_history_input* input));

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_history_geometries_read(const void* record, int32_t slot, void* output);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_history_inputs_write(void* record, const rasm_rhino_history_input* input);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_history_result_update(void* results, int32_t index, const void* geometry);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_history_pause_add(rasm_rhino_session* session, uint32_t document, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_history_replay(uint32_t document);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_history_missing(rasm_rhino_object object, uint8_t* missing);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_text_meshes_read(const void* font, const void* text, double height, double tolerance, void* mesh, rasm_rhino_glyph_mesh_metrics* metrics);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_fonts_missing_read(
    uint32_t document, void* context, void (*receive)(void* context, const rasm_rhino_document_text* _Nullable names, size_t count, uint32_t missing));

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_dimension_layer_read(uint32_t document, rasm_rhino_uuid* layer);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_dimension_layer_set(uint32_t document, rasm_rhino_uuid layer);

RASM_RHINO_END
