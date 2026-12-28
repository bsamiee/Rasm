#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct surface surface;

typedef struct surface_window {
    double x;
    double y;
    double texel;
    uint32_t columns;
    uint32_t rows;
} surface_window;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[nodiscard, gnu::nothrow]] uint32_t surface_open(const char* folder, surface* _Nullable* _Nonnull opened, char* reason, size_t capacity);

[[nodiscard, gnu::nothrow]] uint32_t surface_form(const surface* held, const surface_window* window, const uint32_t* lanes, uint32_t count, float* values, char* reason, size_t capacity);

[[gnu::nothrow]] void surface_close(surface* held);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
