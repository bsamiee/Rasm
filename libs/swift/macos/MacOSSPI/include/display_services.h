#pragma once

#include <stdint.h>

#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGDirectDisplay.h>
#include <CoreGraphics/CGError.h>

#ifdef __OBJC__
#import <Foundation/NSArray.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSValue.h>
#endif

#include "weak_symbol.h"

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __OBJC__

__attribute__((objc_runtime_visible))
@interface KeyboardBrightnessClient : NSObject
- (nullable NSArray<NSNumber*>*)copyKeyboardBacklightIDs NS_SWIFT_NAME(keyboards());
- (BOOL)isKeyboardBuiltIn:(uint64_t)keyboard NS_SWIFT_NAME(isBuiltIn(_:));
- (float)brightnessForKeyboard:(uint64_t)keyboard NS_SWIFT_NAME(brightness(of:));
- (BOOL)setBrightness:(float)brightness forKeyboard:(uint64_t)keyboard NS_SWIFT_NAME(setBrightness(_:of:));
@end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __OBJC__

[[gnu::nothrow]] CF_SWIFT_NAME(isKeyboardBrightnessAvailable()) static inline bool keyboard_brightness_client_is_available(void) {
    const Class client = KeyboardBrightnessClient.class;
    return [client instancesRespondToSelector:@selector(copyKeyboardBacklightIDs)] && [client instancesRespondToSelector:@selector(isKeyboardBuiltIn:)] &&
           [client instancesRespondToSelector:@selector(brightnessForKeyboard:)] && [client instancesRespondToSelector:@selector(setBrightness:forKeyboard:)];
}

#endif

SPI_WEAK_SYMBOL(bool, display_services_can_change_brightness, DisplayServicesCanChangeBrightness, CGDirectDisplayID display);
SPI_WEAK_SYMBOL(CGError, display_services_get_brightness, DisplayServicesGetBrightness, CGDirectDisplayID display, float* brightness);
SPI_WEAK_SYMBOL(CGError, display_services_set_brightness, DisplayServicesSetBrightness, CGDirectDisplayID display, float brightness);

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
