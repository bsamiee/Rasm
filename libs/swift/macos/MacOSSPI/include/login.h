#pragma once

#include <errno.h>
#include <stdint.h>

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFString.h>
#include <os/base.h>

#ifdef __OBJC__
#import <Foundation/NSNotification.h>
#import <Foundation/NSObjCRuntime.h>
#endif

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [VALUES] --------------------------------------------------------------------------

// --- [SESSION_KEYS]

#define kCGSSessionAuditIDKey CFSTR("kCGSSessionAuditIDKey")
#define kCGSSessionScreenIsLocked CFSTR("CGSSessionScreenIsLocked")
#define kCGSSessionSecureInputPID CFSTR("kCGSSessionSecureInputPID")
#define kCGSSessionUniqueSessionUUID CFSTR("CGSSessionUniqueSessionUUID")

// --- [NOTIFICATIONS]

#ifdef __OBJC__

static const NSNotificationName screen_is_locked_notification NS_SWIFT_NAME(screenIsLocked) = @"com.apple.screenIsLocked";
static const NSNotificationName screen_is_unlocked_notification NS_SWIFT_NAME(screenIsUnlocked) = @"com.apple.screenIsUnlocked";
static const NSNotificationName screen_saver_did_start_notification NS_SWIFT_NAME(screenSaverDidStart) = @"com.apple.screensaver.didstart";
static const NSNotificationName screen_saver_did_stop_notification NS_SWIFT_NAME(screenSaverDidStop) = @"com.apple.screensaver.didstop";

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SACLockScreenImmediate()) static inline int32_t sac_lock_screen_immediate(void) {
    extern OS_WEAK_IMPORT OS_NOTHROW int32_t SACLockScreenImmediate(void);
    return &SACLockScreenImmediate != nullptr ? SACLockScreenImmediate() : ENOSYS;
}

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
