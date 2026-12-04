#pragma once
#pragma clang system_header

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/hidsystem/IOHIDLib.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct tcc_service_s* tcc_service_t;

// --- [CONSTANTS] -----------------------------------------------------------------------

extern const CFStringRef kTCCServiceAccessibility;
extern const CFStringRef kTCCServiceListenEvent;
extern const CFStringRef kTCCServicePostEvent;
extern const CFStringRef kTCCServiceScreenCapture;

// --- [OPERATIONS] ----------------------------------------------------------------------

IOHIDAccessType TCCAccessPreflight(CFStringRef service, CFDictionaryRef _Nullable options);
tcc_service_t _Nullable tcc_service_singleton_for_CF_name(CFStringRef name);
int tcc_authorization_changed_for_service_notification_name(tcc_service_t service, char* _Nullable buffer, size_t size);

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
