#pragma once

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFString.h>
#include <os/base.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] CF_SWIFT_NAME(BSKernelPreferenceChanged(_:)) static inline void bs_kernel_preference_changed(CFStringRef domain) {
    extern OS_WEAK_IMPORT OS_NOTHROW void BSKernelPreferenceChanged(CFStringRef domain);
    &BSKernelPreferenceChanged != nullptr ? BSKernelPreferenceChanged(domain) : (void)0;
}

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
