#pragma once

#ifdef __OBJC__

#include <stdbool.h>

#import <AppKit/NSGlassEffectView.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreGraphics/CGColor.h>
#include <CoreGraphics/CGColorSpace.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGImage.h>
#include <CoreGraphics/CGWindow.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSMethodSignature.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
#import <Foundation/NSValue.h>
#include <MacTypes.h>
#import <QuartzCore/CALayer.h>

#include "weak_symbol.h"

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [VALUES] --------------------------------------------------------------------------

#define CA_FILTER_NAME(name, stem, fallback) SPI_WEAK_OBJECT(NSString*, ca_filter_##name, kCAFilter##stem, fallback)
CA_FILTER_NAME(color_brightness, ColorBrightness, @"colorBrightness")
CA_FILTER_NAME(color_matrix, ColorMatrix, @"colorMatrix")
CA_FILTER_NAME(color_saturate, ColorSaturate, @"colorSaturate")
CA_FILTER_NAME(gaussian_blur, GaussianBlur, @"gaussianBlur")
CA_FILTER_NAME(input_amount, InputAmount, @"inputAmount")
CA_FILTER_NAME(input_mask_image, InputMaskImage, @"inputMaskImage")
CA_FILTER_NAME(input_normalize_edges, InputNormalizeEdges, @"inputNormalizeEdges")
CA_FILTER_NAME(input_radius, InputRadius, @"inputRadius")
CA_FILTER_NAME(sdr_normalize, SDRNormalize, @"sdrNormalize")
CA_FILTER_NAME(variable_blur, VariableBlur, @"variableBlur")
#undef CA_FILTER_NAME

// --- [TYPES] ---------------------------------------------------------------------------

struct CACornerRadii {
    CGSize top_left;
    CGSize top_right;
    CGSize bottom_right;
    CGSize bottom_left;
};

__attribute__((objc_runtime_visible))
@interface CAContext : NSObject
@property (nullable, strong) CALayer* layer;
@property (nullable) CGColorSpaceRef colorSpace;
+ (nullable instancetype)contextWithCGSConnection:(UInt32)connection options:(nullable NSDictionary*)options;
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
@property (readonly, copy) NSString* type;
+ (nullable instancetype)filterWithType:(NSString*)type;
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYERS]

@interface CALayer (MacOSSPI)
@property struct CACornerRadii cornerRadii;
@property (nullable) CGColorRef rimColor;
@property double rimWidth;
@property float rimOpacity;
@property BOOL softRim;
@end

[[gnu::nothrow]] CF_SWIFT_NAME(hasLayerCornerRadii()) static inline bool ca_layer_has_corner_radii(void) {
    NSMethodSignature* const getter = [CALayer instanceMethodSignatureForSelector:@selector(cornerRadii)];
    NSMethodSignature* const setter = [CALayer instanceMethodSignatureForSelector:@selector(setCornerRadii:)];
    NSString* const radii = @(@encode(struct CACornerRadii));
    return getter.numberOfArguments == 2 && setter.numberOfArguments == 3 && [@(getter.methodReturnType) isEqualToString:radii] && [@([setter getArgumentTypeAtIndex:2]) isEqualToString:radii];
}

@interface NSGlassEffectView (MacOSSPI)
@property (getter=_variant, setter=set_variant:) NSInteger spi_glassVariant NS_SWIFT_NAME(_variant);
@end

[[gnu::nothrow]] CF_SWIFT_NAME(isLayerContextAvailable()) static inline bool ca_context_is_available(void) { return CAContext.class != Nil; }

[[gnu::nothrow]] CF_SWIFT_NAME(isSDFLayerAvailable()) static inline bool ca_sdf_layer_is_available(void) { return CASDFLayer.class != Nil; }

SPI_WEAK_SYMBOL(CGError, sls_set_window_layer_context, SLSSetWindowLayerContext, SInt32 connection, CGWindowID window, CAContext* context);

// --- [FILTERS]

[[gnu::nothrow]] CAFilter* _Nullable ca_filter_make(NSString* type, NSDictionary<NSString*, NSNumber*>* numbers, CGImageRef _Nullable mask) NS_SWIFT_NAME(makeLayerFilter(_:numbers:mask:));
[[gnu::nothrow]] NSNumber* _Nullable ca_filter_number(CAFilter* filter, NSString* key) NS_SWIFT_NAME(layerFilterNumber(_:for:));
[[gnu::nothrow]] bool ca_filter_has_mask(CAFilter* filter) NS_SWIFT_NAME(layerFilterHasMask(_:));

[[gnu::nothrow]] CF_SWIFT_NAME(isBackdropLayerAvailable()) static inline bool ca_backdrop_layer_is_available(void) {
    return CABackdropLayer.class != Nil && [CAFilter respondsToSelector:@selector(filterWithType:)] && [CAFilter instancesRespondToSelector:@selector(type)];
}

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END

#endif
