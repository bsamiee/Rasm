#pragma once

#import <Foundation/Foundation.h>

#ifdef __cplusplus
#include <stdbool.h>

#include <cstdint>
#else
#include <stdbool.h>
#include <stdint.h>
#endif

#ifdef __cplusplus
#define CDARWIN_EXTERN_C_BEGIN \
    extern "C" { \
    _Pragma("clang assume_nonnull begin")
#define CDARWIN_EXTERN_C_END \
    _Pragma("clang assume_nonnull end") \
    }
#else
#define CDARWIN_EXTERN_C_BEGIN _Pragma("clang assume_nonnull begin")
#define CDARWIN_EXTERN_C_END _Pragma("clang assume_nonnull end")
#endif

CDARWIN_EXTERN_C_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CODE_SIGNING]

__attribute__((nothrow)) OSStatus cd_code_self_signature(void(CF_NOESCAPE ^ visitor)(NSData* requirement, NSData* unique)) NS_SWIFT_NAME(codeSelfSignature(_:));
__attribute__((nothrow)) OSStatus cd_code_static_identifier(NSURL* url, void(CF_NOESCAPE ^ visitor)(NSString* _Nullable identifier)) NS_SWIFT_NAME(codeStaticIdentifier(at:visitor:));

// --- [PROCESS]

__attribute__((nothrow)) int32_t cd_process_disclaim_and_exec(NSString* executable, NSArray<NSString*>* arguments) NS_SWIFT_NAME(processDisclaimAndExec(executable:arguments:));
__attribute__((nothrow)) pid_t cd_process_responsible_pid(pid_t pid) CF_SWIFT_NAME(processResponsiblePID(_:));
__attribute__((nothrow)) NSString* _Nullable cd_process_name(pid_t pid) NS_SWIFT_NAME(processName(of:));

// --- [PRIVACY]

__attribute__((nothrow)) bool cd_privacy_accessibility_trusted(bool prompt) CF_SWIFT_NAME(privacyAccessibilityTrusted(prompt:));

// --- [SCRIPTING]

__attribute__((nothrow)) OSStatus cd_osa_copy_scripting_definition(NSURL* url, void(CF_NOESCAPE ^ visitor)(NSData* data)) NS_SWIFT_NAME(osaCopyScriptingDefinition(at:visitor:));

CDARWIN_EXTERN_C_END
