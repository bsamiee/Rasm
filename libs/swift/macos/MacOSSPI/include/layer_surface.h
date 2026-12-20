#pragma once

#ifdef __OBJC__
#import <AppKit/NSGlassEffectView.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGWindow.h>
#include <MacTypes.h>
#import <QuartzCore/CALayer.h>
#include <objc/runtime.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#include "weak_symbol.h"
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __OBJC__

struct CACornerRadii {
    CGSize top_left;
    CGSize top_right;
    CGSize bottom_right;
    CGSize bottom_left;
};

@interface CALayer (MacOSSPI)
@property struct CACornerRadii cornerRadii;
@property (nullable) CGColorRef rimColor;
@property double rimWidth;
@property float rimOpacity;
@property BOOL softRim;
@end

@interface NSGlassEffectView (MacOSSPI)
@property (getter=_variant, setter=set_variant:) NSInteger spi_glassVariant __attribute__((swift_name("_variant")));
@end

__attribute__((objc_runtime_visible))
@interface CAContext : NSObject
+ (nullable instancetype)contextWithCGSConnection:(UInt32)connection options:(nullable NSDictionary*)options;
@property (nullable, strong) CALayer* layer;
@property (nullable) CGColorSpaceRef colorSpace;
- (void)invalidate;
@end

__attribute__((objc_runtime_visible))
@interface CASDFLayer : CALayer
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] static inline bool ca_layer_has_corner_radii() {
    const Class layer = CALayer.class;
    const Method getter = class_getInstanceMethod(layer, @selector(cornerRadii));
    const char* const encoding = getter != nullptr ? method_getTypeEncoding(getter) : nullptr;
    const Method setter = class_getInstanceMethod(layer, @selector(setCornerRadii:));
    char* const argument = setter != nullptr ? method_copyArgumentType(setter, 2U) : nullptr;
    const bool matches = argument != nullptr && strcmp(argument, @encode(struct CACornerRadii)) == 0;
    free(argument);
    return matches && encoding != nullptr && strncmp(encoding, @encode(struct CACornerRadii), sizeof(@encode(struct CACornerRadii)) - 1) == 0;
}

[[gnu::nothrow]] static inline bool ca_context_is_available() { return CAContext.class != Nil; }

[[gnu::nothrow]] static inline bool ca_sdf_layer_is_available() { return CASDFLayer.class != Nil; }

SPI_WEAK_SYMBOL(CGError, sls_set_window_layer_context, SLSSetWindowLayerContext, SInt32 connection, CGWindowID window, CAContext* context);

#endif

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
