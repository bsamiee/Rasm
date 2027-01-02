#include "appkit.h"

#import <AppKit/NSAppearance.h>
#import <AppKit/NSCursor.h>
#import <AppKit/NSGlassEffectView.h>
#import <AppKit/NSWindow.h>
#include <CoreFoundation/CFBase.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSValue.h>
#include <objc/objc.h>

#include "runtime.hxx"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_non_runtime_protocol))
@protocol SPIAppearanceClass<NSObject>
@optional
- (nullable NSAppearance*)_aquaAppearanceWithAccessibility:(BOOL)accessibility;
- (nullable NSAppearance*)_darkAquaAppearanceWithAccessibility:(BOOL)accessibility;
@end

__attribute__((objc_non_runtime_protocol))
@protocol SPICursor<NSObject>
@optional
- (NSInteger)_coreCursorType;
@end

__attribute__((objc_non_runtime_protocol))
@protocol SPIGlassEffectView<NSObject>
@optional
- (NSInteger)_variant;
- (void)set_variant:(NSInteger)variant;
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

extern "C" bool ns_window_can_override_active_appearance() noexcept {
    return spi::contain(false, [] { return spi::implements<BOOL>(NSWindow.class, @selector(_hasActiveAppearanceIgnoringKeyFocus)); });
}

// --- [APPEARANCES]

extern "C" NSAppearance* _Nullable ns_appearance_aqua(const bool dark, const bool accessibility) noexcept {
    return spi::contain(nil, [=] {
        const auto appearance =
            dark ? spi::reply<BOOL>(
                       NSAppearance.class, @selector(_darkAquaAppearanceWithAccessibility:), [=](id<SPIAppearanceClass> owner) { return [owner _darkAquaAppearanceWithAccessibility:accessibility]; })
                 : spi::reply<BOOL>(
                       NSAppearance.class, @selector(_aquaAppearanceWithAccessibility:), [=](id<SPIAppearanceClass> owner) { return [owner _aquaAppearanceWithAccessibility:accessibility]; });
        return spi::checked<NSAppearance>(appearance.value_or(nil));
    });
}

// --- [CURSORS]

extern "C" NSNumber* _Nullable ns_cursor_core_cursor_type(NSCursor* const cursor) noexcept {
    return spi::boxed(cursor, @selector(_coreCursorType), [](const id<SPICursor> owner) { return [owner _coreCursorType]; });
}

// --- [GLASS]

extern "C" bool ns_glass_effect_view_has_variant() noexcept {
    return spi::contain(false, [] { return spi::has_property<NSInteger>(NSGlassEffectView.class, @selector(_variant), @selector(set_variant:)); });
}

extern "C" NSNumber* _Nullable ns_glass_effect_view_get_variant(NSGlassEffectView* const view) noexcept {
    return spi::boxed(view, @selector(_variant), [](const id<SPIGlassEffectView> owner) { return [owner _variant]; });
}

extern "C" bool ns_glass_effect_view_set_variant(NSGlassEffectView* const view, const NSInteger variant) noexcept {
    return spi::contain(false, [&] {
        const id<SPIGlassEffectView> target = spi::answering<void, NSInteger>(spi::answering<NSInteger>(view, @selector(_variant)), @selector(set_variant:));
        [target set_variant:variant];
        return target != nil && [target _variant] == variant;
    });
}

#pragma clang assume_nonnull end
