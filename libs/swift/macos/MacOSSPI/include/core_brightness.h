#pragma once

#include <stdint.h>

#include <CoreFoundation/CFBase.h>

#ifdef __OBJC__
#import <Foundation/NSArray.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSValue.h>
#endif

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

#ifdef __OBJC__

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_runtime_visible))
@interface KeyboardBrightnessClient : NSObject
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

[[nodiscard, gnu::nothrow]] KeyboardBrightnessClient* _Nullable keyboard_brightness_client_make(void) NS_SWIFT_NAME(KeyboardBrightnessClient.make());
[[nodiscard, gnu::nothrow]] NSArray<NSNumber*>* _Nullable keyboard_backlight_ids(KeyboardBrightnessClient* client) NS_SWIFT_NAME(KeyboardBrightnessClient.keyboards(self:));
[[nodiscard, gnu::nothrow]] NSNumber* _Nullable keyboard_is_built_in(KeyboardBrightnessClient* client, uint64_t keyboard) NS_SWIFT_NAME(KeyboardBrightnessClient.isBuiltIn(self:_:));
[[nodiscard, gnu::nothrow]] NSNumber* _Nullable keyboard_brightness(KeyboardBrightnessClient* client, uint64_t keyboard) NS_SWIFT_NAME(KeyboardBrightnessClient.brightness(self:of:));
[[nodiscard, gnu::nothrow]] bool keyboard_set_brightness(KeyboardBrightnessClient* client, float brightness, uint64_t keyboard) NS_SWIFT_NAME(KeyboardBrightnessClient.setBrightness(self:_:of:));

#endif

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
