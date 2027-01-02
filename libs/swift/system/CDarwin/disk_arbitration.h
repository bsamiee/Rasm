#pragma once

#include <stdint.h>

#include <CoreFoundation/CFAvailability.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFString.h>
#include <DiskArbitration/DADissenter.h>
#include <DiskArbitration/DASession.h>
#include <DiskArbitration/DiskArbitration.h>
#include <sys/types.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

#pragma clang attribute push(__attribute__((external_source_symbol(language = "C", defined_in = "DiskArbitration"))), apply_to = any(type_alias, variable, function))

// --- [VALUES] --------------------------------------------------------------------------

extern const CFStringRef kDADiskDescriptionAppearanceTimeKey;

// --- [TYPES] ---------------------------------------------------------------------------

typedef void (*DADiskListCompleteCallback)(void* _Nullable context);

// --- [OPERATIONS] ----------------------------------------------------------------------

extern pid_t DADissenterGetProcessID(DADissenterRef dissenter);
extern void DARegisterDiskListCompleteCallback(DASessionRef session, DADiskListCompleteCallback callback, void* _Nullable context);

#pragma clang attribute pop

CF_IMPLICIT_BRIDGING_ENABLED

typedef CF_CLOSED_ENUM(uint8_t, da_disk_match) {
    da_disk_match_whole_media CF_SWIFT_NAME(wholeMedia),
        da_disk_match_unformatted_media CF_SWIFT_NAME(unformattedMedia),
            da_disk_match_mountable_volume CF_SWIFT_NAME(mountableVolume), da_disk_match_unrecognized_volume CF_SWIFT_NAME(unrecognizedVolume) } CF_SWIFT_NAME(DADiskMatch);

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(getter:DADiskMatch.criteria(self:)) static inline CF_RETURNS_NOT_RETAINED CFDictionaryRef da_disk_match_criteria(da_disk_match match) {
    switch (match) {
    case da_disk_match_whole_media:
        return kDADiskDescriptionMatchMediaWhole;
    case da_disk_match_unformatted_media:
        return kDADiskDescriptionMatchMediaUnformatted;
    case da_disk_match_mountable_volume:
        return kDADiskDescriptionMatchVolumeMountable;
    case da_disk_match_unrecognized_volume:
        return kDADiskDescriptionMatchVolumeUnrecognized;
    }
    __builtin_unreachable();
}

CF_IMPLICIT_BRIDGING_DISABLED

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
