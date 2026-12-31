#pragma once

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C"
#endif
    [[gnu::nothrow]] int scheduling_client_run(void* _Nonnull queue, void* _Nullable input, void* _Nullable sums, const void* _Nullable output);
