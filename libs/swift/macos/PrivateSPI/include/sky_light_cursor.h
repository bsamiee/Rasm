#pragma once

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_sls_cursor_image_info {
    CGRect bounds;
    CGPoint hot_spot;
    int32_t length;
    int32_t row_bytes;
    int32_t depth;
    int32_t components;
    int32_t bits;
    int32_t frames;
    int32_t duration;
    int32_t reserved;
} rasm_sls_cursor_image_info;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] int32_t rasm_sls_cursor_seed_get();
[[gnu::nothrow]] int32_t rasm_sls_cursor_location_get(int32_t connection, CGPoint* out_location);
[[gnu::nothrow]] int32_t rasm_sls_cursor_warp(int32_t connection, CGPoint location);
[[gnu::nothrow]] int32_t rasm_sls_cursor_scale_get(int32_t connection, float* out_scale);
[[gnu::nothrow]] const char* _Nullable rasm_sls_system_cursor_name_get(int32_t cursor);
[[gnu::nothrow]] int32_t rasm_sls_global_cursor_data_size_get(int32_t connection, int32_t* out_length);
[[gnu::nothrow]] int32_t rasm_sls_global_cursor_data_read(int32_t connection, uint8_t* data, size_t capacity, size_t* out_length, rasm_sls_cursor_image_info* out_info);
[[gnu::nothrow]] int32_t rasm_sls_system_cursor_data_size_get(int32_t connection, int32_t cursor, int32_t* out_length);
[[gnu::nothrow]] int32_t rasm_sls_system_cursor_data_read(int32_t connection, int32_t cursor, uint8_t* data, size_t capacity, size_t* out_length, rasm_sls_cursor_image_info* out_info);
[[gnu::nothrow]] int32_t rasm_sls_core_cursor_data_size_get(int32_t connection, int32_t cursor, int32_t* out_length);
[[gnu::nothrow]] int32_t rasm_sls_core_cursor_data_read(int32_t connection, int32_t cursor, uint8_t* data, size_t capacity, size_t* out_length, rasm_sls_cursor_image_info* out_info);
[[gnu::nothrow]] bool rasm_sls_cursor_core_type_get(CFTypeRef cursor, int32_t* out_type);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
