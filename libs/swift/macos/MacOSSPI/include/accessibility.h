#pragma once

#include <ApplicationServices/ApplicationServices.h> // IWYU pragma: export
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFData.h>
#include <CoreGraphics/CGWindow.h>
#include <stdbool.h>

#include "weak_symbol.h"

#ifdef __OBJC__
#import <AppKit/NSWindow.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSString.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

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

SPI_WEAK_IMPORT(AXError, ax_ui_element_get_window, _AXUIElementGetWindow, AXUIElementRef element, CGWindowID* window);
SPI_WEAK_IMPORT(AXError, ax_ui_element_get_actual_pid, _AXUIElementGetActualPid, AXUIElementRef element, pid_t* pid);
SPI_WEAK_IMPORT(CF_RETURNS_RETAINED AXUIElementRef _Nullable, ax_ui_element_create_with_remote_token, _AXUIElementCreateWithRemoteToken, CFDataRef token);

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
