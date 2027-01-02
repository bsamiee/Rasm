#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rhino_content_data_key {
    rhino_uuid plugin;
    rhino_uuid key;
} rhino_content_data_key;

typedef enum rhino_bake_state : uint32_t { rhino_bake_state_written, rhino_bake_state_submitted, rhino_bake_state_canceled } rhino_bake_state;

typedef struct rhino_bake_surface {
    const uint32_t* _Nullable ancestors;
    const CRhRdkContent* _Nullable material;
    size_t ancestor_count;
    uint32_t document;
    uint32_t object;
} rhino_bake_surface;

typedef struct rhino_bake_request {
    rhino_bake_surface surface;
    uint32_t channel;
    int32_t width;
    int32_t height;
    bool front;
    bool asynchronous;
    bool allow_cancel;
    uint8_t reserved;
} rhino_bake_request;

typedef struct rhino_bake_need {
    bool needed;
    bool double_sided;
} rhino_bake_need;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

[[gnu::nothrow]] rhino_status rhino_content_hold_add(rhino_session* session, int32_t expected_changes, bool wait_cursor, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_content_refresh(const CRhRdkContent* content);

[[gnu::nothrow]] rhino_status rhino_material_channels_copy(const ON_Material* source, ON_Material* target);

// --- [USER_DATA]

[[gnu::nothrow]] rhino_status rhino_content_data_register(rhino_content_data_key key);

[[gnu::nothrow]] rhino_status rhino_content_data_read(const CRhRdkContent* content, rhino_content_data_key key, rhino_rows bytes);

[[gnu::nothrow]] rhino_status rhino_content_data_write(const CRhRdkContent* content, rhino_content_data_key key, const uint8_t* _Nullable data, size_t count);

[[gnu::nothrow]] rhino_status rhino_content_data_remove(const CRhRdkContent* content, rhino_content_data_key key);

// --- [SERIALIZERS]

[[gnu::nothrow]] rhino_status rhino_content_serializer_read(rhino_text extension, bool* registered);

// --- [SELECTION]

[[gnu::nothrow]] rhino_status rhino_content_selection_read(uint32_t document, rhino_content_kind kind, rhino_rows ids);

[[gnu::nothrow]] rhino_status rhino_content_selection_set(uint32_t document, rhino_content_kind kind, const rhino_uuid* _Nullable ids, size_t count);

// --- [BAKING]

[[gnu::nothrow]] rhino_status rhino_texture_bake_need_read(const rhino_bake_surface* surface, uint32_t functions, rhino_uuid renderer, rhino_bake_need* need);

[[gnu::nothrow]] rhino_status rhino_texture_bake(const rhino_bake_request* request, rhino_rows filename, rhino_bake_state* state);

// --- [ENGINES]

[[gnu::nothrow]] rhino_status rhino_universal_render_engine_read(rhino_uuid* id);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
