#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/events/events.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_bake_state : uint32_t { rhino_bake_state_written, rhino_bake_state_submitted, rhino_bake_state_canceled } rhino_bake_state;

typedef enum rhino_variant_kind : uint32_t {
    rhino_variant_kind_null,
    rhino_variant_kind_bool,
    rhino_variant_kind_integer,
    rhino_variant_kind_float,
    rhino_variant_kind_double,
    rhino_variant_kind_color,
    rhino_variant_kind_vector2,
    rhino_variant_kind_vector3,
    rhino_variant_kind_string,
    rhino_variant_kind_uuid,
    rhino_variant_kind_matrix,
    rhino_variant_kind_time,
    rhino_variant_kind_buffer,
    rhino_variant_kind_point4
} rhino_variant_kind;

typedef enum rhino_requirement_context : uint32_t {
    rhino_requirement_context_interface,
    rhino_requirement_context_drop,
    rhino_requirement_context_program
} rhino_requirement_context;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_variant {
    double values[16];
    rhino_uuid id;
    rhino_text text;
    const uint8_t* _Nullable bytes;
    size_t count;
    int64_t time;
    rhino_variant_kind kind;
    uint32_t reserved;
} rhino_variant;

typedef struct rhino_content_data_key {
    rhino_uuid plugin;
    rhino_uuid key;
} rhino_content_data_key;

typedef struct rhino_bake_surface {
    const uint32_t* _Nullable ancestors;
    const void* _Nullable material;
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

// Uninitializes and deletes a caller-owned content hierarchy that has not been attached.
[[gnu::nothrow]] rhino_status rhino_content_discard(void* content);

// --- [DATA]

[[gnu::nothrow]] rhino_status rhino_content_data_register(rhino_content_data_key key);

[[gnu::nothrow]] rhino_status rhino_content_data_read(const void* content, rhino_content_data_key key, rhino_rows bytes);

[[gnu::nothrow]] rhino_status rhino_content_data_write(const void* content, rhino_content_data_key key, const uint8_t* _Nullable data, size_t count);

// --- [REQUIREMENTS]

[[gnu::nothrow]] rhino_status rhino_content_requirement_write(
    void* content, rhino_text parameter, rhino_text requirement, const rhino_variant* value, rhino_requirement_context context);

// --- [SERIALIZERS]

[[gnu::nothrow]] rhino_status rhino_content_serializer_read(rhino_text extension, bool* registered);

// --- [SELECTION]

[[gnu::nothrow]] rhino_status rhino_content_selection_read(uint32_t document, rhino_content_kind kind, rhino_rows ids);

[[gnu::nothrow]] rhino_status rhino_content_selection_set(uint32_t document, rhino_content_kind kind, const rhino_uuid* _Nullable ids, size_t count);

// --- [BAKING]

[[gnu::nothrow]] rhino_status rhino_texture_bake_need_read(const rhino_bake_surface* surface, uint32_t functions, rhino_uuid renderer, rhino_bake_need* need);

[[gnu::nothrow]] rhino_status rhino_texture_bake(const rhino_bake_request* request, rhino_rows filename, rhino_bake_state* state);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
