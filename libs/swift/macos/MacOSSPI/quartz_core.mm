#include "quartz_core.h"

#include <cmath>
#include <compare>
#include <cstdint>

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreGraphics/CGColor.h>
#include <CoreGraphics/CGColorSpace.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGImage.h>
#include <CoreGraphics/CGWindow.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSKeyValueCoding.h>
#import <Foundation/NSNull.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSSet.h>
#import <Foundation/NSString.h>
#import <Foundation/NSValue.h>
#import <QuartzCore/CALayer.h>
#include <objc/objc.h>

#include "runtime.hxx"
#include "window_server.h"

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

@interface CAContext (LayerManagement)
@property (nullable, strong) CALayer* layer;
@property (nullable) CGColorSpaceRef colorSpace;
+ (nullable instancetype)contextWithCGSConnection:(uint32_t)connection options:(nullable NSDictionary*)options;
- (void)invalidate;
@end

@interface CABackdropLayer (Luminance)
@property BOOL enabled;
@property BOOL windowServerAware;
@property double scale;
@property (nullable, copy) NSString* groupName;
@property BOOL allowsFilteredLuma;
@property BOOL tracksLuma;
@property double lumaUpdateRate;
@property CGRect lumaSubrect;
@end

@interface CAFilter (FilterInputs)
@property (readonly, copy) CAFilterType type;
+ (nullable instancetype)filterWithType:(CAFilterType)type;
@end

@interface CALayer (Rim)
@property struct CACornerRadii cornerRadii;
@property (nullable) CGColorRef rimColor;
@property double rimWidth;
@property float rimOpacity;
@property BOOL softRim;
@end

// --- [CAPABILITIES]

extern "C" [[clang::weak_import]] CGError SLSSetWindowLayerContext(sls_connection_id connection, CGWindowID window, CAContext* context);

namespace {

auto supports_backdrop() -> bool {
    return spi::answering<CAFilter*, NSString*>(CAFilter.class, @selector(filterWithType:)) != nil && spi::implements<NSString*>(CAFilter.class, @selector(type))
           && spi::has_property<double>(CABackdropLayer.class, @selector(scale), @selector(setScale:))
           && spi::has_property<BOOL>(CABackdropLayer.class, @selector(windowServerAware), @selector(setWindowServerAware:));
}

auto supports_luminance() -> bool {
    return supports_backdrop() && spi::has_property<BOOL>(CABackdropLayer.class, @selector(enabled), @selector(setEnabled:))
           && spi::has_property<NSString*>(CABackdropLayer.class, @selector(groupName), @selector(setGroupName:))
           && spi::has_property<BOOL>(CABackdropLayer.class, @selector(allowsFilteredLuma), @selector(setAllowsFilteredLuma:))
           && spi::has_property<BOOL>(CABackdropLayer.class, @selector(tracksLuma), @selector(setTracksLuma:))
           && spi::has_property<double>(CABackdropLayer.class, @selector(lumaUpdateRate), @selector(setLumaUpdateRate:))
           && spi::has_property<CGRect>(CABackdropLayer.class, @selector(lumaSubrect), @selector(setLumaSubrect:));
}

auto context_factory() -> Class _Nullable { return spi::answering<CAContext*, std::uint32_t, NSDictionary*>(CAContext.class, @selector(contextWithCGSConnection:options:)); }

}

extern "C" bool ca_capability_is_available(const ca_capability capability) noexcept {
    return spi::contain(false, [capability] {
        switch (capability) {
        case ca_capability_backdrop:
            return supports_backdrop();
        case ca_capability_backdrop_luma:
            return supports_luminance();
        case ca_capability_layer_context:
            return sls_can_create_layer_window() && &SLSSetWindowLayerContext != nullptr && context_factory() != Nil
                   && spi::has_property<CALayer*>(CAContext.class, @selector(layer), @selector(setLayer:))
                   && spi::has_property<CGColorSpaceRef>(CAContext.class, @selector(colorSpace), @selector(setColorSpace:)) && spi::implements<void>(CAContext.class, @selector(invalidate));
        case ca_capability_layer_rim:
            return spi::has_property<CACornerRadii>(CALayer.class, @selector(cornerRadii), @selector(setCornerRadii:))
                   && spi::has_property<CGColorRef>(CALayer.class, @selector(rimColor), @selector(setRimColor:))
                   && spi::has_property<double>(CALayer.class, @selector(rimWidth), @selector(setRimWidth:))
                   && spi::has_property<float>(CALayer.class, @selector(rimOpacity), @selector(setRimOpacity:));
        case ca_capability_sdf_layer:
            return CASDFLayer.class != Nil;
        case ca_capability_window_move:
            return sls_can_move_window();
        }
        __builtin_verbose_trap("quartz_core", "capability outside its enumeration");
    });
}

// --- [CONTEXTS]

extern "C" CAContext* _Nullable ca_context_create(const sls_connection_id connection, NSDictionary* const _Nullable options) noexcept {
    return spi::contain(nil, [&] {
        const Class factory = context_factory();
        return spi::checked<CAContext>([factory contextWithCGSConnection:static_cast<std::uint32_t>(connection) options:options]);
    });
}

extern "C" bool ca_context_configure(CAContext* const context, CALayer* const layer, const CGColorSpaceRef _Nullable color_space) noexcept {
    return spi::contain(false, [&] {
        CAContext* const target = spi::answering<void, CALayer*>(spi::answering<void, CGColorSpaceRef>(context, @selector(setColorSpace:)), @selector(setLayer:));
        target.colorSpace = color_space;
        target.layer = layer;
        return target != nil;
    });
}

extern "C" void ca_context_invalidate_layer(CAContext* const context) noexcept {
    spi::contain([context] {
        CAContext* const target = spi::answering<void>(context, @selector(invalidate));
        @try {
            CAContext* const attached = spi::answering<void, CALayer*>(context, @selector(setLayer:));
            attached.layer = nil;
        } @finally {
            [target invalidate];
        }
    });
}

extern "C" CGError sls_set_window_layer_context(const sls_connection_id connection, const CGWindowID window, CAContext* const context) noexcept {
    return &SLSSetWindowLayerContext != nullptr ? spi::contain(kCGErrorCannotComplete, SLSSetWindowLayerContext, connection, window, context) : kCGErrorNotImplemented;
}

// --- [BACKDROPS]

extern "C" NSNumber* _Nullable ca_backdrop_get_scale(CABackdropLayer* const layer) noexcept {
    return spi::boxed(layer, @selector(scale), [](CABackdropLayer* target) { return target.scale; });
}

extern "C" bool ca_backdrop_set_scale(CABackdropLayer* const layer, const double scale) noexcept {
    return spi::contain(false, [&] {
        CABackdropLayer* const target = spi::answering<void, double>(spi::answering<double>(layer, @selector(scale)), @selector(setScale:));
        target.scale = scale;
        return target != nil && std::is_eq(target.scale <=> scale);
    });
}

extern "C" NSNumber* _Nullable ca_backdrop_is_window_server_aware(CABackdropLayer* const layer) noexcept {
    return spi::boxed(layer, @selector(windowServerAware), [](CABackdropLayer* target) { return target.windowServerAware; });
}

extern "C" void ca_backdrop_set_window_server_aware(CABackdropLayer* const layer, const bool aware) noexcept {
    spi::contain([&] {
        CABackdropLayer* const target = spi::answering<void, BOOL>(layer, @selector(setWindowServerAware:));
        target.windowServerAware = aware;
    });
}

extern "C" bool ca_backdrop_configure_luminance(
    CABackdropLayer* const layer, const bool enabled, const bool aware, const bool filtered, const double scale, NSString* const _Nullable group, const double rate, const CGRect region) noexcept {
    return spi::contain(false, [&] {
        CABackdropLayer* const target = supports_luminance() ? layer : nil;
        target.enabled = enabled;
        target.windowServerAware = aware;
        target.allowsFilteredLuma = filtered;
        target.scale = scale;
        target.groupName = group;
        target.lumaUpdateRate = rate;
        target.lumaSubrect = region;
        return target != nil;
    });
}

extern "C" void ca_backdrop_track_luminance(CABackdropLayer* const layer, const bool tracking) noexcept {
    spi::contain([&] {
        CABackdropLayer* const target = spi::answering<void, BOOL>(layer, @selector(setTracksLuma:));
        target.tracksLuma = tracking;
    });
}

// --- [RIMS]

extern "C" bool ca_layer_set_rim(CALayer* const layer, const struct CACornerRadii radii, const CGColorRef _Nullable color, const double width, const float opacity, const bool soft) noexcept {
    [[clang::no_destroy]] static const bool available = ca_capability_is_available(ca_capability_layer_rim);
    const auto apply = [&] {
        CALayer* const softened = spi::answering<void, BOOL>(layer, @selector(setSoftRim:));
        CALayer* const target = !soft || softened != nil ? layer : nil;
        target.cornerRadii = radii;
        target.rimColor = color;
        target.rimWidth = width;
        target.rimOpacity = opacity;
        softened.softRim = soft;
        return target != nil;
    };
    return available && spi::contain(false, apply);
}

// --- [FILTERS]

namespace {

auto number_for_input(CAFilter* const filter, const CAFilterInput input) -> NSNumber* _Nullable { return spi::checked<NSNumber>([filter dictionaryWithValuesForKeys:@[ input ]][input]); }

auto has_mask(CAFilter* const filter) -> bool {
    NSObject* const mask = [filter dictionaryWithValuesForKeys:@[ ca_filter_input_mask_image ]][ca_filter_input_mask_image];
    return mask != nil && ![mask isKindOfClass:NSNull.class];
}

auto configured(CAFilter* const _Nullable filter, const CAFilterType type, NSDictionary<CAFilterInput, NSNumber*>* const numbers) -> bool {
    CAFilter* const target = spi::answering<NSString*>(filter, @selector(type));
    const auto matches = [&] {
        NSDictionary* const values = [target dictionaryWithValuesForKeys:numbers.allKeys];
        const auto mismatches = [numbers keysOfEntriesPassingTest:^BOOL(CAFilterInput input, NSNumber* number, BOOL*) {
            auto* const actual = spi::checked<NSNumber>(values[input]);
            const bool single = actual != nil && actual.objCType == spi::encoding<float>();
            return actual == nil || !std::isfinite(actual.doubleValue) || !(single ? std::is_eq(actual.floatValue <=> number.floatValue) : [actual isEqualToNumber:number]);
        }];
        return mismatches.count == 0;
    };
    return [target.type isEqualToString:type] && (![type isEqualToString:ca_filter_type_variable_blur] || has_mask(target)) && matches();
}

}

extern "C" NSNumber* _Nullable ca_filter_number(CAFilter* const filter, const CAFilterInput input) noexcept { return spi::contain(nil, number_for_input, filter, input); }

extern "C" bool ca_filter_has_mask(CAFilter* const filter) noexcept { return spi::contain(false, has_mask, filter); }

extern "C" bool ca_filter_matches(CAFilter* const filter, const CAFilterType type, NSDictionary<CAFilterInput, NSNumber*>* const numbers) noexcept {
    return spi::contain(false, configured, filter, type, numbers);
}

extern "C" CAFilter* _Nullable ca_filter_create(const CAFilterType type, NSDictionary<CAFilterInput, NSNumber*>* const numbers, const CGImageRef _Nullable mask) noexcept {
    return spi::contain(nil, [&] {
        const bool masked = [type isEqualToString:ca_filter_type_variable_blur];
        const bool accepts = masked == (mask != nullptr) && numbers[ca_filter_input_mask_image] == nil;
        const Class factory = accepts ? spi::answering<CAFilter*, NSString*>(CAFilter.class, @selector(filterWithType:)) : Nil;
        auto* const filter = spi::checked<CAFilter>([factory filterWithType:type]);
        NSMutableDictionary<CAFilterInput, id>* const inputs = [numbers mutableCopy];
        inputs[ca_filter_input_mask_image] = (__bridge id)mask;
        [filter setValuesForKeysWithDictionary:inputs];
        return configured(filter, type, numbers) ? filter : nil;
    });
}

#pragma clang assume_nonnull end
