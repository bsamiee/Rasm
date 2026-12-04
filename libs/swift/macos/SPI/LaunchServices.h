#pragma once

#include <CoreServices/CoreServices.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef CF_ENUM(int, LSSessionID) {
    kLSDefaultSessionID CF_SWIFT_NAME(default) = -2,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

extern const CFStringRef _kLSPermittedFrontASNsArrayKey;

// --- [OPERATIONS] ----------------------------------------------------------------------

CFTypeRef _Nullable _LSCopyMetaApplicationInformationItem(LSSessionID session, CFStringRef key) CF_RETURNS_RETAINED;

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
