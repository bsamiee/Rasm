#pragma once

#include <stddef.h>
#include <stdint.h>

#include "errors.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

// --- [TEXT]

typedef struct rhino_text {
    const uint16_t* _Nullable units;
    size_t count;
} rhino_text;

typedef struct rhino_text_pair {
    rhino_text key;
    rhino_text value;
} rhino_text_pair;

// --- [ARCHIVES]

typedef struct rhino_archive {
    const uint8_t* _Nullable data;
    size_t count;
    int32_t version;
    uint32_t opennurbs;
} rhino_archive;

// --- [ROWS]

typedef struct rhino_rows {
    void* _Nullable context;
    void (*receive)(void* _Nullable context, const void* _Nullable rows, size_t count);
} rhino_rows;

typedef void* _Nullable (*rhino_take_row)(const void* batch, size_t index);

typedef struct rhino_owned_rows {
    void* _Nullable context;
    rhino_status (*receive)(void* _Nullable context, const void* _Nullable rows, size_t count, const void* batch, rhino_take_row take);
} rhino_owned_rows;

// --- [CANCELLATION]

typedef struct rhino_cancellation {
    void* _Nullable context;
    bool (*_Nullable requested)(void* _Nullable context);
} rhino_cancellation;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
