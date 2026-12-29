#pragma once

#include <CoreGraphics/CGDirectDisplay.h>
#include <CoreGraphics/CGError.h>
#ifdef __OBJC__
#import <Foundation/NSArray.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSValue.h>
#include <stdint.h>
#endif

#include "weak_symbol.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __OBJC__

__attribute__((objc_runtime_visible))
@interface KeyboardBrightnessClient : NSObject
- (nullable NSArray<NSNumber*>*)copyKeyboardBacklightIDs __attribute__((swift_name("keyboards()")));
- (BOOL)isKeyboardBuiltIn:(uint64_t)keyboard __attribute__((swift_name("isBuiltIn(_:)")));
- (float)brightnessForKeyboard:(uint64_t)keyboard __attribute__((swift_name("brightness(of:)")));
- (BOOL)setBrightness:(float)brightness forKeyboard:(uint64_t)keyboard __attribute__((swift_name("setBrightness(_:of:)")));
@end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __OBJC__

[[gnu::nothrow]] static inline bool keyboard_brightness_client_is_available(void) {
    const Class client = KeyboardBrightnessClient.class;
    return [client instancesRespondToSelector:@selector(copyKeyboardBacklightIDs)] && [client instancesRespondToSelector:@selector(isKeyboardBuiltIn:)] &&
           [client instancesRespondToSelector:@selector(brightnessForKeyboard:)] && [client instancesRespondToSelector:@selector(setBrightness:forKeyboard:)];
}

#endif

SPI_WEAK_SYMBOL(bool, display_services_can_change_brightness, DisplayServicesCanChangeBrightness, CGDirectDisplayID display);
SPI_WEAK_SYMBOL(CGError, display_services_get_brightness, DisplayServicesGetBrightness, CGDirectDisplayID display, float* brightness);
SPI_WEAK_SYMBOL(CGError, display_services_set_brightness, DisplayServicesSetBrightness, CGDirectDisplayID display, float brightness);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
