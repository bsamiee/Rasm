#pragma once
#pragma clang system_header

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/hidsystem/IOHIDLib.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [CONSTANTS] -----------------------------------------------------------------------

extern const CFStringRef kTCCServiceAccessibility;
extern const CFStringRef kTCCServiceScreenCapture;

// --- [OPERATIONS] ----------------------------------------------------------------------

IOHIDAccessType TCCAccessPreflight(CFStringRef service, CFDictionaryRef _Nullable options);

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
