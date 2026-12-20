#pragma once

#import <AppKit/NSApplication.h>

@interface NSApplication (ModalWindowOrdering)
- (nonnull instancetype)_orderFrontModalWindow:(nonnull NSWindow*)window relativeToWindow:(nullable NSWindow*)relative_window;
@end
