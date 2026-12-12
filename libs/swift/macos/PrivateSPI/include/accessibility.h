#pragma once

#include <ApplicationServices/ApplicationServices.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[clang::weak_import, gnu::nothrow]] AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID* window);
[[clang::weak_import, gnu::nothrow]] AXError _AXUIElementGetActualPid(AXUIElementRef element, pid_t* pid);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
