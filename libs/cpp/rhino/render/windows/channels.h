#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/objects.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_channel_source_kind : uint32_t {
    rasm_rhino_channel_source_kind_window,
    rasm_rhino_channel_source_kind_channel,
    rasm_rhino_channel_source_kind_effect
} rasm_rhino_channel_source_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_channel_source {
    void* source;
    rasm_rhino_uuid channel;
    rasm_rhino_channel_source_kind kind;
    uint32_t reserved;
} rasm_rhino_channel_source;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_channel_read(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_channel_write(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
