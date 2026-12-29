#pragma once

#ifdef __OBJC__
#import <AppKit/NSGlassEffectView.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreGraphics/CGColor.h>
#include <CoreGraphics/CGColorSpace.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGWindow.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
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

#ifdef __OBJC__

// --- [TYPES] ---------------------------------------------------------------------------

struct CACornerRadii {
    CGSize top_left;
    CGSize top_right;
    CGSize bottom_right;
    CGSize bottom_left;
};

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

__attribute__((objc_runtime_visible))
@interface CABackdropLayer : CALayer
@property BOOL enabled;
@property BOOL windowServerAware;
@property double scale;
@property (nullable, copy) NSString* groupName;
@property BOOL allowsFilteredLuma;
@property BOOL tracksLuma;
@property double lumaUpdateRate;
@property CGRect lumaSubrect;
@end

__attribute__((external_source_symbol(language = "Objective-C", defined_in = "QuartzCore")))
@protocol CABackdropLayerDelegate<CALayerDelegate>
@optional
- (void)backdropLayer:(CABackdropLayer*)layer didChangeLuma:(double)luma;
@end

__attribute__((objc_runtime_visible))
@interface CAFilter : NSObject
+ (nullable instancetype)filterWithType:(NSString*)type;
@property (readonly, copy) NSString* type;
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

#define CA_COLOR_FILTER(name, stem) SPI_WEAK_OBJECT(NSString*, ca_filter_color_##name, kCAFilterColor##stem, @"color" #stem)
CA_COLOR_FILTER(brightness, Brightness)
CA_COLOR_FILTER(matrix, Matrix)
CA_COLOR_FILTER(saturate, Saturate)
#undef CA_COLOR_FILTER

SPI_WEAK_OBJECT(NSString*, ca_filter_gaussian_blur, kCAFilterGaussianBlur, @"gaussianBlur")
SPI_WEAK_OBJECT(NSString*, ca_filter_sdr_normalize, kCAFilterSDRNormalize, @"sdrNormalize")
SPI_WEAK_OBJECT(NSString*, ca_filter_variable_blur, kCAFilterVariableBlur, @"variableBlur")

#define CA_FILTER_INPUT(name, stem) SPI_WEAK_OBJECT(NSString*, ca_filter_input_##name, kCAFilterInput##stem, @"input" #stem)
CA_FILTER_INPUT(amount, Amount)
CA_FILTER_INPUT(mask_image, MaskImage)
CA_FILTER_INPUT(normalize_edges, NormalizeEdges)
CA_FILTER_INPUT(radius, Radius)
#undef CA_FILTER_INPUT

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

[[gnu::nothrow]] static inline bool ca_layer_has_corner_radii(void) {
    const Class layer = CALayer.class;
    Method getter = class_getInstanceMethod(layer, @selector(cornerRadii));
    const char* const encoding = getter != nullptr ? method_getTypeEncoding(getter) : nullptr;
    Method setter = class_getInstanceMethod(layer, @selector(setCornerRadii:));
    char* const argument = setter != nullptr ? method_copyArgumentType(setter, 2U) : nullptr;
    const bool matches = argument != nullptr && strcmp(argument, @encode(struct CACornerRadii)) == 0;
    free(argument);
    return matches && encoding != nullptr && strncmp(encoding, @encode(struct CACornerRadii), sizeof(@encode(struct CACornerRadii)) - 1) == 0;
}

[[gnu::nothrow]] static inline bool ca_context_is_available(void) { return CAContext.class != Nil; }

[[gnu::nothrow]] static inline bool ca_sdf_layer_is_available(void) { return CASDFLayer.class != Nil; }

[[gnu::nothrow]] static inline bool ca_backdrop_layer_is_available(void) {
    return CABackdropLayer.class != Nil && [CAFilter respondsToSelector:@selector(filterWithType:)] && [CAFilter instancesRespondToSelector:@selector(type)];
}

SPI_WEAK_SYMBOL(CGError, sls_set_window_layer_context, SLSSetWindowLayerContext, SInt32 connection, CGWindowID window, CAContext* context);

#endif

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
