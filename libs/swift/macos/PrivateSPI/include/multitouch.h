#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

enum rasm_mt_contact_state : uint32_t {
    rasm_mt_contact_state_not_tracking = 0U,
    rasm_mt_contact_state_start_in_range = 1U,
    rasm_mt_contact_state_hover_in_range = 2U,
    rasm_mt_contact_state_make_touch = 3U,
    rasm_mt_contact_state_touching = 4U,
    rasm_mt_contact_state_break_touch = 5U,
    rasm_mt_contact_state_linger_in_range = 6U,
    rasm_mt_contact_state_out_of_range = 7U,
};

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_mt_contact {
    int32_t path_id;
    int32_t finger_id;
    uint32_t state;
    float x;
    float y;
    float major_axis;
    float minor_axis;
    float angle;
    float pressure;
} rasm_mt_contact;

typedef struct rasm_mt_stream {
    uint64_t handle;
} rasm_mt_stream;

typedef void (*rasm_mt_frame_callback)(uint64_t device_id, const rasm_mt_contact* _Nullable contacts, size_t count, double timestamp, int32_t frame, void* _Nullable context);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEVICES]

[[gnu::nothrow]] bool rasm_mt_available_check();
[[gnu::nothrow]] size_t rasm_mt_device_ids_read(uint64_t* _Nullable out_ids, size_t capacity);
[[gnu::nothrow]] bool rasm_mt_device_is_built_in_check(uint64_t device_id);
[[gnu::nothrow]] bool rasm_mt_device_sender_id_get(uint64_t device_id, uint64_t* out_sender_id);
[[gnu::nothrow]] bool rasm_mt_stream_create(uint64_t device_id, rasm_mt_frame_callback callback, void* _Nullable context, rasm_mt_stream* out_stream);
[[gnu::nothrow]] void rasm_mt_stream_destroy(rasm_mt_stream stream);

// --- [ACTUATOR]

[[gnu::nothrow]] bool rasm_mt_actuator_actuate(uint64_t device_id, int32_t actuation_id, uint32_t flags, float intensity, float duration);

// --- [KEY_MAPPING]

[[gnu::nothrow]] bool rasm_mt_user_key_mapping_set(uint64_t source_usage, uint64_t destination_usage);
[[gnu::nothrow]] bool rasm_mt_user_key_mapping_remove(uint64_t source_usage);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
