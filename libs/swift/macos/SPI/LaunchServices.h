#pragma once
#pragma clang system_header

#include <CoreServices/CoreServices.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [CONSTANTS] -----------------------------------------------------------------------

static const int kLSDefaultSessionID = -2;

extern const CFStringRef _kLSPermittedFrontASNsArrayKey;

// --- [OPERATIONS] ----------------------------------------------------------------------

CFTypeRef _Nullable _LSCopyMetaApplicationInformationItem(int session, CFStringRef key) CF_RETURNS_RETAINED;

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
