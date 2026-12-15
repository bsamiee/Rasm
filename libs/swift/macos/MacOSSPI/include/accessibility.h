#pragma once

#include <ApplicationServices/ApplicationServices.h> // IWYU pragma: export
#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGWindow.h>
#include <stdbool.h>

#ifdef __OBJC__
#import <AppKit/NSWindow.h>

@interface NSWindow (MacOSSPI)
- (void)_zoomFill:(nullable id)sender;
- (void)_zoomCenter:(nullable id)sender;
- (void)_zoomLeft:(nullable id)sender;
- (void)_zoomRight:(nullable id)sender;
- (void)_zoomTop:(nullable id)sender;
- (void)_zoomBottom:(nullable id)sender;
- (void)_zoomTopLeft:(nullable id)sender;
- (void)_zoomTopRight:(nullable id)sender;
- (void)_zoomBottomLeft:(nullable id)sender;
- (void)_zoomBottomRight:(nullable id)sender;
- (void)_zoomUndo:(nullable id)sender;
@end
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] bool ax_is_process_trusted(CFStringRef _Nullable bundle_identifier, bool prompt);

[[clang::weak_import, gnu::nothrow]] AXError ax_ui_element_get_window(AXUIElementRef element, CGWindowID* window) __asm__("__AXUIElementGetWindow");
[[clang::weak_import, gnu::nothrow]] AXError ax_ui_element_get_actual_pid(AXUIElementRef element, pid_t* pid) __asm__("__AXUIElementGetActualPid");

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
