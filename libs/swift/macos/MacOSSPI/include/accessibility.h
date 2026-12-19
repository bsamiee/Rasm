#pragma once

#include <ApplicationServices/ApplicationServices.h> // IWYU pragma: export
#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGWindow.h>
#include <stdbool.h>

#include "weak_symbol.h"

#ifdef __OBJC__
#import <AppKit/NSWindow.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSString.h>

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

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] bool ax_is_process_trusted(CFStringRef _Nullable bundle_identifier, bool prompt);
#if defined(__OBJC__) && defined(__MAC_27_3)
[[gnu::nothrow]] bool ax_is_process_trusted_for_applications(NSArray<NSString*>* bundle_identifiers, bool prompt) CF_SWIFT_NAME(ax_is_process_trusted(_:_:)) API_AVAILABLE(macos(27.3));
#endif

SPI_WEAK_IMPORT(AXError, ax_ui_element_get_window, _AXUIElementGetWindow, AXUIElementRef element, CGWindowID* window);
SPI_WEAK_IMPORT(AXError, ax_ui_element_get_actual_pid, _AXUIElementGetActualPid, AXUIElementRef element, pid_t* pid);

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
