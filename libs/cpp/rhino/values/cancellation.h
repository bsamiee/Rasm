#pragma once

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_cancellation {
    void* _Nullable context;
    bool (*_Nullable requested)(void* _Nullable context);
} rasm_rhino_cancellation;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
