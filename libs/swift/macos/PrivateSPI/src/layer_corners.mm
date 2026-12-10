#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <AppKit/NSWindow.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreGraphics/CGColor.h>
#include <CoreGraphics/CGColorSpace.h>
#include <CoreGraphics/CGError.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
#import <QuartzCore/CALayer.h>
#import <objc/runtime.h>

#include <cstdint>
#include <string_view>

#include "boundary.hpp"
#include "window_overlay.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Rasm_ca_corner_radii {
    CGSize top_left;
    CGSize top_right;
    CGSize bottom_right;
    CGSize bottom_left;
};

static_assert(sizeof(Rasm_ca_corner_radii) == sizeof(rasm_overlay_corner_radii) * 2U);
static_assert(sizeof(rasm_overlay_corner_radii) == 32U);

}

@interface CALayer (RASMLayerCorners)
@property Rasm_ca_corner_radii cornerRadii;
@property (nullable) CGColorRef rimColor;
@property double rimWidth;
@property float rimOpacity;
@end

__attribute__((objc_runtime_visible))
@interface CAContext : NSObject
+ (nullable instancetype)contextWithCGSConnection:(std::uint32_t)connection options:(nullable NSDictionary*)options;
@property (nullable, strong) CALayer* layer;
@property (nullable) CGColorSpaceRef colorSpace;
- (void)invalidate;
@end

__attribute__((objc_runtime_visible))
@interface NSWMWindowCoordinator : NSObject
- (void)performTransactionUsingBlock:(void (^)(NSObject* transaction))block;
@end

__attribute__((weak_import))
@interface WMWindowOrderingInfo : NSObject
+ (nullable instancetype)infoWithWindow:(NSString*)window_id positioned:(NSUInteger)position relativeTo:(nullable NSString*)other_window_id;
- (void)setCGOtherWindowID:(std::uint32_t)window_id;
@end

__attribute__((weak_import))
@interface WMWindowTransactionAction : NSObject
+ (nullable instancetype)actionForOrderingWindowWithInfo:(id)info fences:(nullable id)fences;
@end

@interface NSWindow (RASMWindowManagement)
- (nullable NSString*)_persistentIdentifierForWindowManagement;
@end

@interface NSObject (RASMTransactionActions)
- (void)addAction:(id)action;
@end

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" {

[[gnu::nothrow]] std::int32_t rasm_raw_sls_set_window_layer_context(std::int32_t connection, std::uint32_t window_id, CFTypeRef context) __asm__("_SLSSetWindowLayerContext")
    __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_set_window_property(std::int32_t connection, std::uint32_t window_id, CFStringRef property, CFTypeRef value) __asm__("_SLSSetWindowProperty")
    __attribute__((weak_import));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto corner_radii_type_matches() noexcept -> bool {
    const auto getter = class_getInstanceMethod([CALayer class], @selector(cornerRadii));
    if (getter == nullptr) {
        return false;
    }
    const char* const encoding = method_getTypeEncoding(static_cast<Method _Nonnull>(getter));
    return encoding != nullptr && std::string_view{encoding}.starts_with("{CACornerRadii={CGSize=dd}{CGSize=dd}{CGSize=dd}{CGSize=dd}}");
}

auto layer_rim_supported() noexcept -> bool {
    const Class cls = [CALayer class];
    return cls != Nil && corner_radii_type_matches() && [cls instancesRespondToSelector:@selector(setCornerRadii:)] && [cls instancesRespondToSelector:@selector(setRimColor:)] &&
           [cls instancesRespondToSelector:@selector(setRimWidth:)] && [cls instancesRespondToSelector:@selector(setRimOpacity:)];
}

auto wm_ordering_supported() noexcept -> bool {
    const Class coordinator = [NSWMWindowCoordinator class];
    const Class info = [WMWindowOrderingInfo class];
    const Class action = [WMWindowTransactionAction class];
    return coordinator != Nil && info != Nil && action != Nil && [coordinator instancesRespondToSelector:@selector(performTransactionUsingBlock:)] &&
           [info respondsToSelector:@selector(infoWithWindow:positioned:relativeTo:)] && [info instancesRespondToSelector:@selector(setCGOtherWindowID:)] &&
           [action respondsToSelector:@selector(actionForOrderingWindowWithInfo:fences:)];
}

}

extern "C" bool rasm_layer_rim_available_check() noexcept { return rasm::private_spi::contain(false, layer_rim_supported); }

extern "C" bool rasm_layer_rim_set(const CFTypeRef layer, const rasm_overlay_corner_radii radii, const CGColorRef _Nullable rim_color, const double rim_width, const float rim_opacity) noexcept {
    return rasm::private_spi::contain(false, [&] {
        CALayer* const ca_layer = rasm::private_spi::objc_cast((__bridge NSObject*)layer, [CALayer class]);
        if (ca_layer == nil || !layer_rim_supported()) {
            return false;
        }
        ca_layer.cornerRadii = Rasm_ca_corner_radii{
            .top_left = CGSize{.width = radii.top_leading, .height = radii.top_leading},
            .top_right = CGSize{.width = radii.top_trailing, .height = radii.top_trailing},
            .bottom_right = CGSize{.width = radii.bottom_trailing, .height = radii.bottom_trailing},
            .bottom_left = CGSize{.width = radii.bottom_leading, .height = radii.bottom_leading},
        };
        ca_layer.rimColor = rim_color;
        ca_layer.rimWidth = rim_width;
        ca_layer.rimOpacity = rim_opacity;
        return true;
    });
}

extern "C" bool rasm_ca_context_available_check() noexcept {
    return rasm::private_spi::contain(false, [] {
        const Class cls = [CAContext class];
        return cls != Nil && [cls respondsToSelector:@selector(contextWithCGSConnection:options:)] && [cls instancesRespondToSelector:@selector(setLayer:)] &&
               [cls instancesRespondToSelector:@selector(setColorSpace:)] && [cls instancesRespondToSelector:@selector(invalidate)];
    });
}

extern "C" CFTypeRef _Nullable rasm_ca_context_create(const std::int32_t connection, const CFDictionaryRef _Nullable options) noexcept {
    return rasm::private_spi::contain(nullptr, [&] -> CFTypeRef {
        const Class cls = [CAContext class];
        if (cls == Nil || ![cls respondsToSelector:@selector(contextWithCGSConnection:options:)]) {
            return nullptr;
        }
        CAContext* const context = [cls contextWithCGSConnection:static_cast<std::uint32_t>(connection) options:(__bridge NSDictionary*)options];
        return context != nil ? (__bridge_retained CFTypeRef)context : nullptr;
    });
}

extern "C" bool rasm_ca_context_layer_set(const CFTypeRef context, const CFTypeRef _Nullable layer) noexcept {
    return rasm::private_spi::contain(false, [&] {
        CAContext* const ca_context = rasm::private_spi::objc_cast((__bridge NSObject*)context, [CAContext class]);
        if (ca_context == nil || ![ca_context respondsToSelector:@selector(setLayer:)]) {
            return false;
        }
        CALayer* const ca_layer = rasm::private_spi::objc_cast((__bridge NSObject*)layer, [CALayer class]);
        if (layer != nullptr && ca_layer == nil) {
            return false;
        }
        ca_context.layer = ca_layer;
        return true;
    });
}

extern "C" bool rasm_ca_context_color_space_set(const CFTypeRef context, const CGColorSpaceRef _Nullable color_space) noexcept {
    return rasm::private_spi::contain(false, [&] {
        CAContext* const ca_context = rasm::private_spi::objc_cast((__bridge NSObject*)context, [CAContext class]);
        if (ca_context == nil || ![ca_context respondsToSelector:@selector(setColorSpace:)]) {
            return false;
        }
        ca_context.colorSpace = color_space;
        return true;
    });
}

extern "C" void rasm_ca_context_invalidate(const CFTypeRef context) noexcept {
    rasm::private_spi::contain([&] {
        CAContext* const ca_context = rasm::private_spi::objc_cast((__bridge NSObject*)context, [CAContext class]);
        if (ca_context != nil && [ca_context respondsToSelector:@selector(invalidate)]) {
            [ca_context invalidate];
        }
    });
}

extern "C" std::int32_t rasm_sls_window_layer_context_set(const std::int32_t connection, const std::uint32_t window_id, const CFTypeRef context) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return &rasm_raw_sls_set_window_layer_context != nullptr ? rasm_raw_sls_set_window_layer_context(connection, window_id, context) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_window_capture_ignore_set(const std::int32_t connection, const std::uint32_t window_id, const bool ignore) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        if (&rasm_raw_sls_set_window_property == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        return rasm_raw_sls_set_window_property(connection, window_id, CFSTR("IgnoreForScreencaptureWindowSelection"), ignore ? kCFBooleanTrue : kCFBooleanFalse);
    });
}

extern "C" bool rasm_wm_ordering_available_check() noexcept { return rasm::private_spi::contain(false, wm_ordering_supported); }

extern "C" bool rasm_wm_window_order_relative(const CFTypeRef window, const std::int32_t order, const std::uint32_t relative_window_id) noexcept {
    return rasm::private_spi::contain(false, [&] {
        NSWindow* const ns_window = rasm::private_spi::objc_cast((__bridge NSObject*)window, [NSWindow class]);
        if (!wm_ordering_supported() || ns_window == nil || ![ns_window respondsToSelector:@selector(_persistentIdentifierForWindowManagement)]) {
            return false;
        }
        NSString* const wm_id = [ns_window _persistentIdentifierForWindowManagement];
        if (wm_id == nil) {
            return false;
        }
        const NSUInteger position = order > 0 ? 1ULL : (order < 0 ? 2ULL : 0ULL);
        WMWindowOrderingInfo* const info = [WMWindowOrderingInfo infoWithWindow:wm_id positioned:position relativeTo:nil];
        if (info == nil) {
            return false;
        }
        [info setCGOtherWindowID:relative_window_id];
        WMWindowTransactionAction* const action = [WMWindowTransactionAction actionForOrderingWindowWithInfo:info fences:nil];
        if (action == nil) {
            return false;
        }
        NSWMWindowCoordinator* const coordinator = [[NSWMWindowCoordinator alloc] init];
        if (coordinator == nil) {
            return false;
        }
        [coordinator performTransactionUsingBlock:^(NSObject* const transaction) {
            if ([transaction respondsToSelector:@selector(addAction:)]) {
                [transaction addAction:action];
            }
        }];
        return true;
    });
}
