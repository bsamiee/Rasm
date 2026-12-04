#pragma once
#pragma clang system_header

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CGEventTypes.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [CONSTANTS] -----------------------------------------------------------------------

static const CGEventType CGAnyInputEventType CF_SWIFT_NAME(kCGAnyInputEventType) = kCGAnyInputEventType;
extern const CFStringRef kCGSPackagesDisplayIdentifierKey;
extern const CFStringRef kCGSPackagesMainDisplayIdentifier;
extern const CFStringRef kCGSPackagesSpacesKey;
extern const CFStringRef kCGSPackagesCurrentSpaceKey;
extern const CFStringRef kCGSWorkspaceSpaceIDKey;

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
