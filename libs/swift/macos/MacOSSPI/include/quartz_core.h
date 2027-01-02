#pragma once

#include <stdbool.h>
#include <stdint.h>

#include <CoreFoundation/CFAvailability.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreGraphics/CGColor.h>
#include <CoreGraphics/CGColorSpace.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGImage.h>
#include <CoreGraphics/CGWindow.h>
#include <os/base.h>

#include "window_server.h"

#ifdef __OBJC__
#import <Foundation/NSDictionary.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
#import <Foundation/NSValue.h>
#import <QuartzCore/CALayer.h>
#endif

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef CF_CLOSED_ENUM(uint8_t, ca_capability) {
    ca_capability_backdrop,
    ca_capability_backdrop_luma OS_SWIFT_NAME(backdropLuma),
    ca_capability_layer_context OS_SWIFT_NAME(layerContext),
    ca_capability_layer_rim OS_SWIFT_NAME(layerRim),
    ca_capability_sdf_layer OS_SWIFT_NAME(sdfLayer),
    ca_capability_window_move OS_SWIFT_NAME(windowMove)
} CF_SWIFT_NAME(CACapability);

// --- [LAYERS]

struct CACornerRadii {
    CGSize top_left;
    CGSize top_right;
    CGSize bottom_right;
    CGSize bottom_left;
};

[[nodiscard, gnu::nothrow]] bool ca_capability_is_available(ca_capability capability) CF_SWIFT_NAME(getter:CACapability.isAvailable(self:));

#ifdef __OBJC__

#ifdef __swift__
@class CALayer;
#endif

__attribute__((objc_runtime_visible))
@interface CAContext : NSObject
@end

__attribute__((objc_runtime_visible))
@interface CASDFLayer : CALayer
@end

__attribute__((objc_runtime_visible))
@interface CABackdropLayer : CALayer
@end

__attribute__((external_source_symbol(language = "Objective-C", defined_in = "QuartzCore")))
@protocol CABackdropLayerDelegate<CALayerDelegate>
@optional
- (void)backdropLayer:(CABackdropLayer*)layer didChangeLuma:(double)luma;
@end

// --- [FILTERS]

typedef NSString* CAFilterType NS_TYPED_EXTENSIBLE_ENUM;

static const CAFilterType ca_filter_type_color_brightness NS_SWIFT_NAME(colorBrightness) = @"colorBrightness";
static const CAFilterType ca_filter_type_color_matrix NS_SWIFT_NAME(colorMatrix) = @"colorMatrix";
static const CAFilterType ca_filter_type_color_saturate NS_SWIFT_NAME(colorSaturate) = @"colorSaturate";
static const CAFilterType ca_filter_type_gaussian_blur NS_SWIFT_NAME(gaussianBlur) = @"gaussianBlur";
static const CAFilterType ca_filter_type_sdr_normalize NS_SWIFT_NAME(sdrNormalize) = @"sdrNormalize";
static const CAFilterType ca_filter_type_variable_blur NS_SWIFT_NAME(variableBlur) = @"variableBlur";

typedef NSString* CAFilterInput NS_TYPED_EXTENSIBLE_ENUM;

static const CAFilterInput ca_filter_input_amount NS_SWIFT_NAME(amount) = @"inputAmount";
static const CAFilterInput ca_filter_input_mask_image NS_SWIFT_NAME(maskImage) = @"inputMaskImage";
static const CAFilterInput ca_filter_input_normalize_edges NS_SWIFT_NAME(normalizeEdges) = @"inputNormalizeEdges";
static const CAFilterInput ca_filter_input_radius NS_SWIFT_NAME(radius) = @"inputRadius";

__attribute__((objc_runtime_visible))
@interface CAFilter : NSObject
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTEXTS]

[[nodiscard, gnu::nothrow]] CAContext* _Nullable ca_context_create(sls_connection_id connection, NSDictionary* _Nullable options) NS_SWIFT_NAME(SLSConnectionID.makeLayerContext(self:options:));
[[nodiscard, gnu::nothrow]] bool ca_context_configure(CAContext* context, CALayer* layer, CGColorSpaceRef _Nullable color_space) NS_SWIFT_NAME(CAContext.configure(self:layer:colorSpace:));
[[gnu::nothrow]] void ca_context_invalidate_layer(CAContext* context) NS_SWIFT_NAME(CAContext.invalidateLayer(self:));
[[nodiscard, gnu::nothrow]] CGError sls_set_window_layer_context(sls_connection_id connection, CGWindowID window, CAContext* context) CF_SWIFT_NAME(SLSConnectionID.setWindowLayerContext(self:_:_:));

// --- [BACKDROPS]

[[nodiscard, gnu::nothrow]] NSNumber* _Nullable ca_backdrop_get_scale(CABackdropLayer* layer) NS_SWIFT_NAME(getter:CABackdropLayer.captureScale(self:));
[[nodiscard, gnu::nothrow]] bool ca_backdrop_set_scale(CABackdropLayer* layer, double scale) NS_SWIFT_NAME(CABackdropLayer.setCaptureScale(self:_:));
[[nodiscard, gnu::nothrow]] NSNumber* _Nullable ca_backdrop_is_window_server_aware(CABackdropLayer* layer) NS_SWIFT_NAME(getter:CABackdropLayer.isWindowServerAware(self:));
[[gnu::nothrow]] void ca_backdrop_set_window_server_aware(CABackdropLayer* layer, bool aware) NS_SWIFT_NAME(CABackdropLayer.setWindowServerAware(self:_:));
[[nodiscard, gnu::nothrow]] bool ca_backdrop_configure_luminance(CABackdropLayer* layer, bool enabled, bool aware, bool filtered, double scale, NSString* _Nullable group, double rate, CGRect region)
    NS_SWIFT_NAME(CABackdropLayer.configureLuminance(self:enabled:windowServerAware:allowsFilteredLuma:scale:groupName:updateRate:region:));
[[gnu::nothrow]] void ca_backdrop_track_luminance(CABackdropLayer* layer, bool tracking) NS_SWIFT_NAME(CABackdropLayer.trackLuminance(self:_:));

// --- [RIMS]

[[nodiscard, gnu::nothrow]] bool ca_layer_set_rim(CALayer* layer, struct CACornerRadii radii, CGColorRef _Nullable color, double width, float opacity, bool soft)
    NS_SWIFT_NAME(CALayer.setRim(self:cornerRadii:color:width:opacity:soft:));

// --- [FILTER_INPUTS]

[[nodiscard, gnu::nothrow]] CAFilter* _Nullable ca_filter_create(CAFilterType type, NSDictionary<CAFilterInput, NSNumber*>* numbers, CGImageRef _Nullable mask)
    NS_SWIFT_NAME(CAFilter.make(_:numbers:mask:));
[[nodiscard, gnu::nothrow]] bool ca_filter_matches(CAFilter* filter, CAFilterType type, NSDictionary<CAFilterInput, NSNumber*>* numbers) NS_SWIFT_NAME(CAFilter.matches(self:_:numbers:));
[[nodiscard, gnu::nothrow]] NSNumber* _Nullable ca_filter_number(CAFilter* filter, CAFilterInput input) NS_SWIFT_NAME(CAFilter.number(self:for:));
[[nodiscard, gnu::nothrow]] bool ca_filter_has_mask(CAFilter* filter) NS_SWIFT_NAME(getter:CAFilter.hasMask(self:));

#endif

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
