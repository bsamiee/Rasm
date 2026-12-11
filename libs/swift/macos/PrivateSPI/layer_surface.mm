#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "layer_surface.h"

#import <AppKit/NSGlassEffectView.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFString.h>
#include <CoreGraphics/CGColor.h>
#include <CoreGraphics/CGColorSpace.h>
#include <CoreGraphics/CGError.h>
#import <Foundation/NSObject.h>
#import <QuartzCore/CALayer.h>
#import <objc/runtime.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <memory>
#include <string_view>

#include "boundary.hpp"
#include "sky_light_connection.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Rasm_ca_corner_radii {
    CGSize top_left;
    CGSize top_right;
    CGSize bottom_right;
    CGSize bottom_left;
};

static_assert(sizeof(Rasm_ca_corner_radii) == sizeof(rasm_corner_radii) * 2U);
static_assert(sizeof(rasm_corner_radii) == 32U);
static_assert(alignof(rasm_corner_radii) == 8U);

}

@interface CALayer (RASMLayerSurface)
@property Rasm_ca_corner_radii cornerRadii;
@property (nullable) CGColorRef rimColor;
@property double rimWidth;
@property float rimOpacity;
@property BOOL softRim;
@end

@interface NSGlassEffectView (RASMGlassVariantSPI)
- (NSInteger)_variant;
- (void)set_variant:(NSInteger)variant;
@end

__attribute__((objc_runtime_visible))
@interface CAContext : NSObject
+ (nullable instancetype)contextWithCGSConnection:(std::uint32_t)connection options:(nullable NSDictionary*)options;
@property (nullable, strong) CALayer* layer;
@property (nullable) CGColorSpaceRef colorSpace;
- (void)invalidate;
@end

__attribute__((objc_runtime_visible))
@interface CASDFLayer : CALayer
@end

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" {

[[gnu::nothrow]] std::int32_t rasm_raw_sls_set_window_layer_context(std::int32_t connection, std::uint32_t window_id, CFTypeRef context) __asm__("_SLSSetWindowLayerContext")
    __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_set_window_property(std::int32_t connection, std::uint32_t window_id, CFStringRef property, CFTypeRef value) __asm__("_SLSSetWindowProperty")
    __attribute__((weak_import));
}

// --- [SERVICES] ------------------------------------------------------------------------

struct rasm_ca_context {
public:
    explicit rasm_ca_context(CAContext* const held) noexcept
        : context_{held} {}

    ~rasm_ca_context() noexcept { invalidate(); }

    rasm_ca_context(rasm_ca_context&&) = delete;
    auto operator=(rasm_ca_context&&) -> rasm_ca_context& = delete;

    auto retain() noexcept -> void { ref_count_.fetch_add(1U, std::memory_order_relaxed); }

    auto release_is_last() noexcept -> bool { return ref_count_.fetch_sub(1U, std::memory_order_acq_rel) == 1U; }

    auto invalidate() noexcept -> void {
        if (invalidated_.exchange(1U, std::memory_order_acq_rel) == 0U) {
            rasm::private_spi::contain([&] {
                if ([context_ respondsToSelector:@selector(invalidate)]) {
                    [context_ invalidate];
                }
            });
        }
    }

    auto set_layer(CALayer* const _Nullable layer) const noexcept -> bool {
        if (![context_ respondsToSelector:@selector(setLayer:)]) {
            return false;
        }
        context_.layer = layer;
        return true;
    }

    auto set_color_space(const CGColorSpaceRef _Nullable color_space) const noexcept -> bool {
        if (![context_ respondsToSelector:@selector(setColorSpace:)]) {
            return false;
        }
        context_.colorSpace = color_space;
        return true;
    }

    auto raw_cf() const noexcept -> CFTypeRef { return (__bridge CFTypeRef)context_; }

private:
    CAContext* context_;
    std::atomic<std::uint32_t> ref_count_{1U};
    std::atomic<std::uint32_t> invalidated_{0U};
};

static_assert(sizeof(rasm_ca_context) == 16U);
static_assert(alignof(rasm_ca_context) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYERS]

namespace {

auto corner_radii_type_matches() noexcept -> bool {
    const auto getter = class_getInstanceMethod([CALayer class], @selector(cornerRadii));
    const char* const encoding = getter != nullptr ? method_getTypeEncoding(static_cast<Method _Nonnull>(getter)) : nullptr;
    return encoding != nullptr && std::string_view{encoding}.starts_with("{CACornerRadii={CGSize=dd}{CGSize=dd}{CGSize=dd}{CGSize=dd}}");
}

auto layer_rim_supported() noexcept -> bool {
    const Class cls = [CALayer class];
    return cls != Nil && corner_radii_type_matches() && [cls instancesRespondToSelector:@selector(setCornerRadii:)] && [cls instancesRespondToSelector:@selector(setRimColor:)] &&
           [cls instancesRespondToSelector:@selector(setRimWidth:)] && [cls instancesRespondToSelector:@selector(setRimOpacity:)];
}

}

extern "C" bool rasm_layer_rim_available_check() noexcept { return rasm::private_spi::contain(false, layer_rim_supported); }

extern "C" bool
rasm_layer_rim_set(const CFTypeRef layer, const rasm_corner_radii radii, const CGColorRef _Nullable rim_color, const double rim_width, const float rim_opacity, const bool soft_rim) noexcept {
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
        if ([ca_layer respondsToSelector:@selector(setSoftRim:)]) {
            ca_layer.softRim = soft_rim;
        }
        return true;
    });
}

extern "C" bool rasm_ca_sdf_layer_available_check() noexcept {
    return rasm::private_spi::contain(false, [] { return [CASDFLayer class] != Nil; });
}

// --- [CONTEXTS]

extern "C" bool rasm_ca_context_available_check() noexcept {
    return rasm::private_spi::contain(false, [] {
        const Class cls = [CAContext class];
        return cls != Nil && [cls respondsToSelector:@selector(contextWithCGSConnection:options:)] && [cls instancesRespondToSelector:@selector(setLayer:)] &&
               [cls instancesRespondToSelector:@selector(setColorSpace:)] && [cls instancesRespondToSelector:@selector(invalidate)];
    });
}

extern "C" rasm_ca_context* _Nullable rasm_ca_context_create(const std::int32_t connection, const CFDictionaryRef _Nullable options) noexcept {
    return rasm::private_spi::contain(std::unique_ptr<rasm_ca_context>{},
                                      [&] {
                                          const Class cls = [CAContext class];
                                          CAContext* const context = (cls != Nil && [cls respondsToSelector:@selector(contextWithCGSConnection:options:)])
                                                                         ? [cls contextWithCGSConnection:static_cast<std::uint32_t>(connection) options:(__bridge NSDictionary*)options]
                                                                         : nil;
                                          return context != nil ? std::make_unique<rasm_ca_context>(context) : std::unique_ptr<rasm_ca_context>{};
                                      })
        .release();
}

extern "C" void rasm_ca_context_retain(rasm_ca_context* const context) noexcept { context->retain(); }

extern "C" void rasm_ca_context_release(rasm_ca_context* const context) noexcept {
    if (context->release_is_last()) {
        rasm::private_spi::contain([&] { std::unique_ptr<rasm_ca_context>{context}.reset(); });
    }
}

extern "C" bool rasm_ca_context_layer_set(rasm_ca_context* const context, const CFTypeRef _Nullable layer) noexcept {
    return rasm::private_spi::contain(false, [&] {
        CALayer* const ca_layer = rasm::private_spi::objc_cast((__bridge NSObject*)layer, [CALayer class]);
        return (layer == nullptr || ca_layer != nil) && context->set_layer(ca_layer);
    });
}

extern "C" bool rasm_ca_context_color_space_set(rasm_ca_context* const context, const CGColorSpaceRef _Nullable color_space) noexcept {
    return rasm::private_spi::contain(false, [&] { return context->set_color_space(color_space); });
}

extern "C" void rasm_ca_context_invalidate(rasm_ca_context* const context) noexcept { context->invalidate(); }

extern "C" std::int32_t rasm_sls_window_layer_context_set(const std::int32_t connection, const std::uint32_t window_id, rasm_ca_context* const context) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_set_window_layer_context>(static_cast<std::int32_t>(kCGErrorNotImplemented), connection, window_id, context->raw_cf());
}

extern "C" std::int32_t rasm_sls_window_capture_ignore_set(const std::int32_t connection, const std::uint32_t window_id, const bool ignore) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_set_window_property>(
        static_cast<std::int32_t>(kCGErrorNotImplemented), connection, window_id, CFSTR("IgnoreForScreencaptureWindowSelection"), ignore ? kCFBooleanTrue : kCFBooleanFalse);
}

// --- [GLASS]

extern "C" bool rasm_glass_variant_available_check() noexcept {
    return rasm::private_spi::contain(false, [] {
        const Class cls = [NSGlassEffectView class];
        return cls != Nil && [cls instancesRespondToSelector:@selector(_variant)] && [cls instancesRespondToSelector:@selector(set_variant:)];
    });
}

extern "C" bool rasm_glass_variant_set(const CFTypeRef glass_view, const std::int64_t variant) noexcept {
    return rasm::private_spi::contain(false, [&] {
        NSGlassEffectView* const view = rasm::private_spi::objc_cast((__bridge NSObject*)glass_view, [NSGlassEffectView class]);
        if (view == nil || ![view respondsToSelector:@selector(_variant)] || ![view respondsToSelector:@selector(set_variant:)]) {
            return false;
        }
        const NSInteger clamped = static_cast<NSInteger>(std::clamp<std::int64_t>(variant, 0, 21));
        [view set_variant:clamped];
        return [view _variant] == clamped;
    });
}
