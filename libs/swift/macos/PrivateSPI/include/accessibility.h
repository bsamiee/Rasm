#pragma once

#include <ApplicationServices/ApplicationServices.h> // IWYU pragma: export
#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGWindow.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[clang::weak_import, gnu::nothrow]] AXError ax_ui_element_get_window(AXUIElementRef element, CGWindowID* window) __asm__("__AXUIElementGetWindow") CF_SWIFT_NAME(_AXUIElementGetWindow(_:_:));
[[clang::weak_import, gnu::nothrow]] AXError ax_ui_element_get_actual_pid(AXUIElementRef element, pid_t* pid) __asm__("__AXUIElementGetActualPid") CF_SWIFT_NAME(_AXUIElementGetActualPid(_:_:));

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
