#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/hidsystem/IOHIDLib.h>
#include <bsm/audit.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct tcc_service_s* tcc_service_t;

// --- [CONSTANTS] -----------------------------------------------------------------------

extern const CFStringRef kTCCServiceAccessibility;
extern const CFStringRef kTCCServiceAppleEvents;
extern const CFStringRef kTCCServiceCamera;
extern const CFStringRef kTCCServiceDeveloperTool;
extern const CFStringRef kTCCServiceListenEvent;
extern const CFStringRef kTCCServiceMicrophone;
extern const CFStringRef kTCCServicePasteboard;
extern const CFStringRef kTCCServicePostEvent;
extern const CFStringRef kTCCServiceScreenCapture;
extern const CFStringRef kTCCServiceSystemPolicyAllFiles;
extern const CFStringRef kTCCServiceSystemPolicyDesktopFolder;
extern const CFStringRef kTCCServiceSystemPolicyDocumentsFolder;
extern const CFStringRef kTCCServiceSystemPolicyDownloadsFolder;
extern const CFStringRef kTCCServiceSystemPolicyNetworkVolumes;
extern const CFStringRef kTCCServiceSystemPolicyRemovableVolumes;

// --- [OPERATIONS] ----------------------------------------------------------------------

IOHIDAccessType TCCAccessPreflight(CFStringRef service, CFDictionaryRef _Nullable options);
IOHIDAccessType TCCAccessPreflightWithAuditToken(CFStringRef service, audit_token_t token, CFDictionaryRef _Nullable options);
int TCCAccessCheckAuditToken(CFStringRef service, audit_token_t token, CFDictionaryRef _Nullable options);
Boolean TCCAccessRestricted(CFStringRef service);
tcc_service_t _Nullable tcc_service_singleton_for_CF_name(CFStringRef name);
int tcc_authorization_changed_for_service_notification_name(tcc_service_t service, char* _Nullable buffer, size_t size);

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
