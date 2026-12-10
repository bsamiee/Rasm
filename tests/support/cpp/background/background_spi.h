#pragma once

#import <AppKit/NSApplication.h>
#import <AppKit/NSWindow.h>

NS_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

@interface NSApplication (SPI)
- (void)_orderFrontModalWindow:(NSWindow*)window relativeToWindow:(nullable NSWindow*)relative;
@end

NS_ASSUME_NONNULL_END
