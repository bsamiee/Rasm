#pragma once

#import <AppKit/NSApplication.h>
#import <AppKit/NSWindow.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

@interface NSApplication (ModalWindowOrdering)
- (nonnull instancetype)_orderFrontModalWindow:(nonnull NSWindow*)window relativeToWindow:(nullable NSWindow*)relative_window;
@end
