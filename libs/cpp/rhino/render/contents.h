#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/events/events.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_bake_state : uint32_t { rasm_rhino_bake_state_written, rasm_rhino_bake_state_submitted, rasm_rhino_bake_state_canceled } rasm_rhino_bake_state;

typedef enum rasm_rhino_variant_kind : uint32_t {
    rasm_rhino_variant_kind_null,
    rasm_rhino_variant_kind_bool,
    rasm_rhino_variant_kind_integer,
    rasm_rhino_variant_kind_float,
    rasm_rhino_variant_kind_double,
    rasm_rhino_variant_kind_color,
    rasm_rhino_variant_kind_vector2,
    rasm_rhino_variant_kind_vector3,
    rasm_rhino_variant_kind_string,
    rasm_rhino_variant_kind_uuid,
    rasm_rhino_variant_kind_matrix,
    rasm_rhino_variant_kind_time,
    rasm_rhino_variant_kind_buffer,
    rasm_rhino_variant_kind_point4
} rasm_rhino_variant_kind;

typedef enum rasm_rhino_requirement_context : uint32_t {
    rasm_rhino_requirement_context_interface,
    rasm_rhino_requirement_context_drop,
    rasm_rhino_requirement_context_program
} rasm_rhino_requirement_context;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_variant {
    double values[16];
    rasm_rhino_uuid id;
    rasm_rhino_text text;
    const uint8_t* _Nullable bytes;
    size_t count;
    int64_t time;
    rasm_rhino_variant_kind kind;
    uint32_t reserved;
} rasm_rhino_variant;

typedef struct rasm_rhino_content_data_key {
    rasm_rhino_uuid plugin;
    rasm_rhino_uuid key;
} rasm_rhino_content_data_key;

typedef struct rasm_rhino_bake_surface {
    const uint32_t* _Nullable ancestors;
    const void* _Nullable material;
    size_t ancestor_count;
    uint32_t document;
    uint32_t object;
} rasm_rhino_bake_surface;

typedef struct rasm_rhino_bake_request {
    rasm_rhino_bake_surface surface;
    uint32_t channel;
    int32_t width;
    int32_t height;
    bool front;
    bool asynchronous;
    bool allow_cancel;
    uint8_t reserved;
} rasm_rhino_bake_request;

typedef struct rasm_rhino_bake_need {
    bool needed;
    bool double_sided;
} rasm_rhino_bake_need;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DATA]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_data_register(rasm_rhino_content_data_key key);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_data_read(const void* content, rasm_rhino_content_data_key key, rasm_rhino_rows bytes);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_data_write(const void* content, rasm_rhino_content_data_key key, const uint8_t* _Nullable data, size_t count);

// --- [REQUIREMENTS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_requirement_write(
    void* content, rasm_rhino_text parameter, rasm_rhino_text requirement, const rasm_rhino_variant* value, rasm_rhino_requirement_context context);

// --- [SERIALIZERS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_serializer_read(rasm_rhino_text extension, bool* registered);

// --- [SELECTION]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_selection_read(uint32_t document, rasm_rhino_content_kind kind, rasm_rhino_rows ids);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_selection_set(uint32_t document, rasm_rhino_content_kind kind, const rasm_rhino_uuid* _Nullable ids, size_t count);

// --- [BAKING]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_texture_bake_need_read(const rasm_rhino_bake_surface* surface, uint32_t functions, rasm_rhino_uuid renderer, rasm_rhino_bake_need* need);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_texture_bake(const rasm_rhino_bake_request* request, rasm_rhino_rows filename, rasm_rhino_bake_state* state);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
