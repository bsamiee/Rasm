#pragma once

#include <CoreFoundation/CFBase.h>

#ifdef __OBJC__
#import <AppKit/NSAppearance.h>
#import <AppKit/NSCursor.h>
#import <AppKit/NSGlassEffectView.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSValue.h>
#endif

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [VALUES] --------------------------------------------------------------------------

#define kNSApplicationProcessSerialNumberHigh "NSApplicationProcessSerialNumberHigh"
#define kNSApplicationProcessSerialNumberLow "NSApplicationProcessSerialNumberLow"

#ifdef __OBJC__

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __swift__
@class NSAppearance;
@class NSCursor;
@class NSGlassEffectView;
@class NSWindow;
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

@interface NSWindow (ActiveAppearance)
@property (readonly, getter=_hasActiveAppearanceIgnoringKeyFocus) BOOL spi_hasActiveAppearanceIgnoringKeyFocus NS_SWIFT_NAME(hasActiveAppearanceIgnoringKeyFocus);
- (void)_zoomFill:(nullable id)sender;
- (void)_zoomCenter:(nullable id)sender;
- (void)_zoomLeft:(nullable id)sender;
- (void)_zoomRight:(nullable id)sender;
- (void)_zoomTop:(nullable id)sender;
- (void)_zoomBottom:(nullable id)sender;
- (void)_zoomTopLeft:(nullable id)sender;
- (void)_zoomTopRight:(nullable id)sender;
- (void)_zoomBottomLeft:(nullable id)sender;
- (void)_zoomBottomRight:(nullable id)sender;
- (void)_zoomLeftAndRight:(nullable id)sender;
- (void)_zoomRightAndLeft:(nullable id)sender;
- (void)_zoomTopAndBottom:(nullable id)sender;
- (void)_zoomBottomAndTop:(nullable id)sender;
- (void)_zoomQuarters:(nullable id)sender;
- (void)_zoomLeftThreeUp:(nullable id)sender;
- (void)_zoomRightThreeUp:(nullable id)sender;
- (void)_zoomTopThreeUp:(nullable id)sender;
- (void)_zoomBottomThreeUp:(nullable id)sender;
- (void)_zoomUntile:(nullable id)sender;
@end

[[nodiscard, gnu::nothrow]] NS_SWIFT_NONISOLATED bool ns_window_can_override_active_appearance(void) NS_SWIFT_NAME(NSWindow.canOverrideActiveAppearance());

// --- [APPEARANCES]

[[nodiscard, gnu::nothrow]] NSAppearance* _Nullable ns_appearance_aqua(bool dark, bool accessibility) NS_SWIFT_NAME(NSAppearance.aqua(dark:accessibility:));

// --- [CURSORS]

[[nodiscard, gnu::nothrow]] NS_SWIFT_MAIN_ACTOR NSNumber* _Nullable ns_cursor_core_cursor_type(NSCursor* cursor) NS_SWIFT_NAME(getter:NSCursor.coreCursorType(self:));

// --- [GLASS]

[[nodiscard, gnu::nothrow]] NS_SWIFT_NONISOLATED bool ns_glass_effect_view_has_variant(void) NS_SWIFT_NAME(NSGlassEffectView.hasVariant());
[[nodiscard, gnu::nothrow]] NS_SWIFT_MAIN_ACTOR NSNumber* _Nullable ns_glass_effect_view_get_variant(NSGlassEffectView* view) NS_SWIFT_NAME(getter:NSGlassEffectView.variant(self:));
[[nodiscard, gnu::nothrow]] NS_SWIFT_MAIN_ACTOR bool ns_glass_effect_view_set_variant(NSGlassEffectView* view, NSInteger variant) NS_SWIFT_NAME(NSGlassEffectView.setVariant(self:_:));

#endif

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
