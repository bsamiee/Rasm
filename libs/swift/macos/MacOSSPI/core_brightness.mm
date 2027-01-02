#include "core_brightness.h"

#include <cstdint>

#import <Foundation/NSArray.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSValue.h>
#include <objc/objc.h>

#include "runtime.hxx"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_non_runtime_protocol))
@protocol SPIKeyboardBrightness<NSObject>
@optional
- (nullable NSArray<NSNumber*>*)copyKeyboardBacklightIDs;
- (BOOL)isKeyboardBuiltIn:(std::uint64_t)keyboard;
- (float)brightnessForKeyboard:(std::uint64_t)keyboard;
- (BOOL)setBrightness:(float)brightness forKeyboard:(std::uint64_t)keyboard;
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" KeyboardBrightnessClient* _Nullable keyboard_brightness_client_make() noexcept {
    return spi::contain(nil, [] { return [KeyboardBrightnessClient new]; });
}

extern "C" NSArray<NSNumber*>* _Nullable keyboard_backlight_ids(KeyboardBrightnessClient* const client) noexcept {
    return spi::contain(nil, [client] {
        const id reader = spi::answering<BOOL, std::uint64_t>(client, @selector(isKeyboardBuiltIn:));
        const auto ids = spi::reply(reader, @selector(copyKeyboardBacklightIDs), [](id<SPIKeyboardBrightness> owner) { return [owner copyKeyboardBacklightIDs]; });
        return spi::checked<NSArray<NSNumber*>>(ids.value_or(nil));
    });
}

extern "C" NSNumber* _Nullable keyboard_is_built_in(KeyboardBrightnessClient* const client, const std::uint64_t keyboard) noexcept {
    return spi::boxed<std::uint64_t>(client, @selector(isKeyboardBuiltIn:), [keyboard](id<SPIKeyboardBrightness> owner) { return [owner isKeyboardBuiltIn:keyboard]; });
}

extern "C" NSNumber* _Nullable keyboard_brightness(KeyboardBrightnessClient* const client, const std::uint64_t keyboard) noexcept {
    return spi::boxed<std::uint64_t>(client, @selector(brightnessForKeyboard:), [keyboard](id<SPIKeyboardBrightness> owner) { return [owner brightnessForKeyboard:keyboard]; });
}

extern "C" bool keyboard_set_brightness(KeyboardBrightnessClient* const client, const float brightness, const std::uint64_t keyboard) noexcept {
    return spi::contain(false, [&] {
        const auto set = [=](id<SPIKeyboardBrightness> owner) { return [owner setBrightness:brightness forKeyboard:keyboard]; };
        return spi::reply<float, std::uint64_t>(client, @selector(setBrightness:forKeyboard:), set).value_or(NO) == YES;
    });
}

#pragma clang assume_nonnull end
