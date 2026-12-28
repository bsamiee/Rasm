#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef uint32_t rhino_object_type;

typedef enum rhino_content_kind : uint32_t {
    rhino_content_kind_unset = 0U,
    rhino_content_kind_material = 1U << 0U,
    rhino_content_kind_environment = 1U << 1U,
    rhino_content_kind_texture = 1U << 2U
} rhino_content_kind;

typedef struct rhino_uuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} rhino_uuid;

typedef struct rhino_object {
    uint32_t document;
    rhino_uuid id;
} rhino_object;

typedef struct rhino_component_index {
    int32_t type;
    int32_t index;
} rhino_component_index;

typedef struct rhino_object_component {
    rhino_object object;
    rhino_component_index component;
} rhino_object_component;

typedef struct rhino_object_reference {
    rhino_object_component component;
    uint32_t runtime_serial;
} rhino_object_reference;

typedef struct rhino_range {
    uint32_t first;
    uint32_t count;
} rhino_range;

typedef struct rhino_handle {
    uint32_t index;
    uint32_t generation;
    uint32_t pool;
} rhino_handle;

typedef struct rhino_session rhino_session;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto operator==(const rhino_handle& left, const rhino_handle& right) noexcept -> bool { return left.index == right.index && left.generation == right.generation && left.pool == right.pool; }
#endif
