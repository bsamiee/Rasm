#pragma once

#import <AppKit/NSApplication.h>

@protocol SPIModalWindowOrdering
@optional
- (nonnull instancetype)_orderFrontModalWindow:(nonnull NSWindow*)window relativeToWindow:(nullable NSWindow*)relativeWindow;
@end

@interface NSApplication (PrivateModalOrdering) <SPIModalWindowOrdering>
@end
