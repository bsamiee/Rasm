#pragma once

#include <CoreFoundation/CFBase.h>

#ifdef __OBJC__
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSString.h>
#import <UniformTypeIdentifiers/UTType.h>
#endif

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __OBJC__

[[nodiscard, gnu::nothrow]] NSString* _Nullable ut_type_symbol_name(UTType* type, NSString* _Nullable variant, bool allows_non_variant_match)
    NS_SWIFT_NAME(symbolName(of:variant:allowingNonVariantMatch:));

#endif

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
