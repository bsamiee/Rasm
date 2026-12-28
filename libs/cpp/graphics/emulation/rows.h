#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

void emulation_rows_dispatch(uint32_t count, uint32_t workers, void (*form)(const void* kernel, uint32_t row), const void* kernel);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
