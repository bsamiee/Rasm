#pragma once

#import <AppKit/NSApplication.h>
#import <AppKit/NSWindow.h>

NS_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

@protocol RASMBackgroundSpi
@optional
- (void)_orderFrontModalWindow:(NSWindow*)window relativeToWindow:(nullable NSWindow*)relative;
@end

@interface NSApplication (SPI) <RASMBackgroundSpi>
@end

NS_ASSUME_NONNULL_END
