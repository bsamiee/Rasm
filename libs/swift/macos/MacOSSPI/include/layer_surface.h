#pragma once

#ifdef __OBJC__
#import <AppKit/NSGlassEffectView.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreGraphics/CGColor.h>
#include <CoreGraphics/CGColorSpace.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGWindow.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSMethodSignature.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
#include <MacTypes.h>
#import <QuartzCore/CALayer.h>
#include <stdbool.h>
#include <string.h>

#include "weak_symbol.h"

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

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
@property (getter=_variant, setter=set_variant:) NSInteger spi_glassVariant NS_SWIFT_NAME(_variant);
@end

[[gnu::nothrow]] CF_SWIFT_NAME(hasLayerCornerRadii()) static inline bool ca_layer_has_corner_radii(void) {
    NSMethodSignature* const getter = [CALayer instanceMethodSignatureForSelector:@selector(cornerRadii)];
    NSMethodSignature* const setter = [CALayer instanceMethodSignatureForSelector:@selector(setCornerRadii:)];
    const char* const radii = @encode(struct CACornerRadii);
    return getter.numberOfArguments == 2 && setter.numberOfArguments == 3 && strcmp(getter.methodReturnType, radii) == 0 && strcmp([setter getArgumentTypeAtIndex:2], radii) == 0;
}

[[gnu::nothrow]] CF_SWIFT_NAME(isLayerContextAvailable()) static inline bool ca_context_is_available(void) { return CAContext.class != Nil; }

[[gnu::nothrow]] CF_SWIFT_NAME(isSDFLayerAvailable()) static inline bool ca_sdf_layer_is_available(void) { return CASDFLayer.class != Nil; }

[[gnu::nothrow]] CF_SWIFT_NAME(isBackdropLayerAvailable()) static inline bool ca_backdrop_layer_is_available(void) {
    return CABackdropLayer.class != Nil && [CAFilter respondsToSelector:@selector(filterWithType:)] && [CAFilter instancesRespondToSelector:@selector(type)];
}

SPI_WEAK_SYMBOL(CGError, sls_set_window_layer_context, SLSSetWindowLayerContext, SInt32 connection, CGWindowID window, CAContext* context);

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
#endif
