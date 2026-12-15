#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/objects.h"
#include "rhino/values/text.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_render_file_result : uint32_t {
    rasm_rhino_render_file_result_success,
    rasm_rhino_render_file_result_open_read_fail,
    rasm_rhino_render_file_result_open_write_fail,
    rasm_rhino_render_file_result_read_fail,
    rasm_rhino_render_file_result_write_fail,
    rasm_rhino_render_file_result_read_exception,
    rasm_rhino_render_file_result_write_exception,
    rasm_rhino_render_file_result_wrong_renderer
} rasm_rhino_render_file_result;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_create(uint32_t document, const void* view, int32_t width, int32_t height, void* _Nullable* _Nonnull window);

[[gnu::nothrow]] void rasm_rhino_render_window_destroy(void* _Nullable window);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_channel_add(void* window, rasm_rhino_uuid channel, uint32_t pixel_size);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_channel_show(void* window, rasm_rhino_uuid channel);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_window_save(const void* window, rasm_rhino_text filename, rasm_rhino_uuid renderer, bool saves_alpha, rasm_rhino_render_file_result* result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_frame_write(const void* window, rasm_rhino_text filename, rasm_rhino_render_file_result* result);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
