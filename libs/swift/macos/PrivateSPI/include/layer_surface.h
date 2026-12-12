#pragma once

#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGGeometry.h>
#include <stdint.h>

#include "weak_symbol.h"

#ifdef __OBJC__
#import <AppKit/NSGlassEffectView.h>
#import <QuartzCore/CALayer.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct CACornerRadii {
    CGSize top_left;
    CGSize top_right;
    CGSize bottom_right;
    CGSize bottom_left;
};

#ifdef __OBJC__

@interface CALayer (PrivateSPI)
@property struct CACornerRadii cornerRadii;
@property (nullable) CGColorRef rimColor;
@property double rimWidth;
@property float rimOpacity;
@property BOOL softRim;
@end

@interface NSGlassEffectView (PrivateSPI)
@property (setter=set_variant:) NSInteger _variant;
@end

__attribute__((objc_runtime_visible))
@interface CAContext : NSObject
+ (nullable instancetype)contextWithCGSConnection:(uint32_t)connection options:(nullable NSDictionary*)options;
@property (nullable, strong) CALayer* layer;
@property (nullable) CGColorSpaceRef colorSpace;
- (void)invalidate;
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

SPI_WEAK_FUNCTION(CGError, SLSSetWindowLayerContext, int32_t connection, uint32_t window, CAContext* context);

#endif

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
