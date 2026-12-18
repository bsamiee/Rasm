#pragma once

#import <AppKit/NSApplication.h>

@protocol SPIModalWindowOrdering
@optional
- (nonnull instancetype)_orderFrontModalWindow:(nonnull NSWindow*)window relativeToWindow:(nullable NSWindow*)relative_window;
@end

@interface NSApplication (PrivateModalOrdering) <SPIModalWindowOrdering>
@end
