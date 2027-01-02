#pragma once

#include <stdint.h>

#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGDirectDisplay.h>
#include <CoreGraphics/CGError.h>
#include <os/base.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DISPLAYS]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(DisplayServicesCanChangeBrightness(_:)) static inline bool display_services_can_change_brightness(CGDirectDisplayID display) {
    extern OS_WEAK_IMPORT OS_NOTHROW bool DisplayServicesCanChangeBrightness(CGDirectDisplayID display);
    return &DisplayServicesCanChangeBrightness != nullptr && DisplayServicesCanChangeBrightness(display);
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(DisplayServicesGetBrightness(_:_:)) static inline CGError display_services_get_brightness(CGDirectDisplayID display, float* CF_NOESCAPE brightness) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(display_services_get_brightness) DisplayServicesGetBrightness;
    return &DisplayServicesGetBrightness != nullptr ? DisplayServicesGetBrightness(display, brightness) : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(DisplayServicesSetBrightness(_:_:)) static inline CGError display_services_set_brightness(CGDirectDisplayID display, float brightness) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(display_services_set_brightness) DisplayServicesSetBrightness;
    return &DisplayServicesSetBrightness != nullptr ? DisplayServicesSetBrightness(display, brightness) : kCGErrorNotImplemented;
}

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
