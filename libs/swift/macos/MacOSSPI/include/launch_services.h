#pragma once

#include <CoreFoundation/CFBase.h>
#include <MacTypes.h>
#include <stdint.h>

#include "weak_symbol.h"

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [VALUES] --------------------------------------------------------------------------

enum : int32_t { ls_default_session_id CF_SWIFT_NAME(kLSDefaultSessionID) = -2 };

// --- [OPERATIONS] ----------------------------------------------------------------------

CF_IMPLICIT_BRIDGING_ENABLED
SPI_WEAK_VALUE(CFStringRef _Nullable, ls_permitted_front_asns_array_key, _kLSPermittedFrontASNsArrayKey, nullptr)
CF_IMPLICIT_BRIDGING_DISABLED

SPI_WEAK_SYMBOL(Boolean, ls_asn_extract_high_and_low_parts, _LSASNExtractHighAndLowParts, CFTypeRef serial, uint32_t* high, uint32_t* low);
SPI_WEAK_SYMBOL(CF_RETURNS_RETAINED CFTypeRef _Nullable, ls_copy_meta_application_information_item, _LSCopyMetaApplicationInformationItem, int32_t session, CFStringRef key);

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
