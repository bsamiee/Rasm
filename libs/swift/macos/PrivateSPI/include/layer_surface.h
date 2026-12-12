#pragma once

#include <CoreFoundation/CFCGTypes.h>

#ifdef __OBJC__
#import <AppKit/NSGlassEffectView.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGWindow.h>
#include <MacTypes.h>
#import <QuartzCore/CALayer.h>

#include "weak_symbol.h"
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct __attribute__((swift_name("CACornerRadii"))) ca_corner_radii {
    CGSize top_left;
    CGSize top_right;
    CGSize bottom_right;
    CGSize bottom_left;
};

#ifdef __OBJC__

@interface CALayer (PrivateSPI)
@property struct ca_corner_radii cornerRadii;
@property (nullable) CGColorRef rimColor;
@property double rimWidth;
@property float rimOpacity;
@property BOOL softRim;
@end

@interface NSGlassEffectView (PrivateSPI)
@property (getter=_variant, setter=set_variant:) NSInteger spi_glassVariant __attribute__((swift_name("_variant")));
@end

__attribute__((objc_runtime_visible))
@interface CAContext : NSObject
+ (nullable instancetype)contextWithCGSConnection:(UInt32)connection options:(nullable NSDictionary*)options;
@property (nullable, strong) CALayer* layer;
@property (nullable) CGColorSpaceRef colorSpace;
- (void)invalidate;
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

SPI_WEAK_FUNCTION(CGError, SLSSetWindowLayerContext, SInt32 connection, CGWindowID window, CAContext* context);

#endif

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
