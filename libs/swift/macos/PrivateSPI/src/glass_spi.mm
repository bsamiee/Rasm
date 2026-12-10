#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <AppKit/NSGlassEffectView.h>
#import <AppKit/NSStatusItem.h>
#import <AppKit/NSStatusItemExpandedInterfaceSession.h>
#include <CoreFoundation/CFBase.h>
#import <Foundation/NSObject.h>
#import <QuartzCore/CALayer.h>

#include <algorithm>
#include <cstdint>
#include <limits>

#include "boundary.hpp"
#include "window_overlay.h"

// --- [TYPES] ---------------------------------------------------------------------------

@interface NSGlassEffectView (RASMGlassVariantSPI)
- (NSInteger)_variant;
- (void)set_variant:(NSInteger)variant;
@end

@interface NSStatusItem (RASMExpandedSessionSPI)
- (void)_beginExpandedInterfaceSession:(double)timestamp;
- (void)_endExpandedInterfaceSession:(BOOL)end animate:(BOOL)animate;
@end

__attribute__((objc_runtime_visible))
@interface CASDFLayer : CALayer
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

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

extern "C" bool rasm_ca_sdf_layer_available_check() noexcept {
    return rasm::private_spi::contain(false, [] { return [CASDFLayer class] != Nil; });
}

extern "C" CFTypeRef _Nullable rasm_status_item_expanded_session_begin(const CFTypeRef status_item) noexcept {
    return rasm::private_spi::contain(nullptr, [&] -> CFTypeRef {
        NSStatusItem* const item = rasm::private_spi::objc_cast((__bridge NSObject*)status_item, [NSStatusItem class]);
        if (item == nil || ![item respondsToSelector:@selector(_beginExpandedInterfaceSession:)]) {
            return nullptr;
        }
        [item _beginExpandedInterfaceSession:std::numeric_limits<double>::max()];
        NSStatusItemExpandedInterfaceSession* const session = item.expandedInterfaceSession;
        return session != nil ? (__bridge_retained CFTypeRef)session : (__bridge_retained CFTypeRef)item;
    });
}

extern "C" void rasm_status_item_expanded_session_end(const CFTypeRef _Nullable session) noexcept {
    rasm::private_spi::contain([&] {
        if (session == nullptr) {
            return;
        }
        NSObject* const object = (__bridge_transfer NSObject*)session;
        if ([object isKindOfClass:[NSStatusItemExpandedInterfaceSession class]]) {
            [static_cast<NSStatusItemExpandedInterfaceSession*>(object) cancel];
            return;
        }
        if ([object isKindOfClass:[NSStatusItem class]] && [object respondsToSelector:@selector(_endExpandedInterfaceSession:animate:)]) {
            [static_cast<NSStatusItem*>(object) _endExpandedInterfaceSession:YES animate:NO];
        }
    });
}
