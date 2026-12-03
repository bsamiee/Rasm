#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>

#include <crt_externs.h>
#include <libproc.h>
#include <spawn.h>
#include <unistd.h>

#include <array>
#include <cerrno>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "CAutomation.h"
#include "cf.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" OSStatus ca_code_self_signature(void (CF_NOESCAPE ^visitor)(NSData* requirement, NSData* unique)) noexcept {
    @autoreleasepool {
        ca::CfRef<SecCodeRef> running;
        OSStatus status = SecCodeCopySelf(kSecCSDefaultFlags, std::out_ptr(running));
        if (status != errSecSuccess || !running) {
            return status == errSecSuccess ? errSecCSUnsigned : status;
        }
        ca::CfRef<SecStaticCodeRef> static_code;
        status = SecCodeCopyStaticCode(running.get(), kSecCSDefaultFlags, std::out_ptr(static_code));
        if (status != errSecSuccess || !static_code) {
            return status == errSecSuccess ? errSecCSUnsigned : status;
        }
        ca::CfRef<SecRequirementRef> designated;
        status = SecCodeCopyDesignatedRequirement(static_code.get(), kSecCSDefaultFlags, std::out_ptr(designated));
        if (status != errSecSuccess || !designated) {
            return status == errSecSuccess ? errSecCSUnsigned : status;
        }
        ca::CfRef<CFDataRef> requirement;
        status = SecRequirementCopyData(designated.get(), kSecCSDefaultFlags, std::out_ptr(requirement));
        if (status != errSecSuccess || !requirement) {
            return status == errSecSuccess ? errSecCSUnsigned : status;
        }
        ca::CfRef<CFDictionaryRef> info;
        status = SecCodeCopySigningInformation(static_code.get(), kSecCSDefaultFlags, std::out_ptr(info));
        if (status != errSecSuccess || !info) {
            return status == errSecSuccess ? errSecCSUnsigned : status;
        }
        const CFTypeRef raw_unique = CFDictionaryGetValue(info.get(), kSecCodeInfoUnique);
        if (raw_unique == nullptr || CFGetTypeID(raw_unique) != CFDataGetTypeID()) {
            return errSecCSUnsigned;
        }
        visitor((__bridge NSData*)requirement.get(), (__bridge NSData*)raw_unique);
        return errSecSuccess;
    }
}

extern "C" OSStatus ca_code_static_identifier(NSURL* url, void (CF_NOESCAPE ^visitor)(NSString* _Nullable identifier)) noexcept {
    @autoreleasepool {
        ca::CfRef<SecStaticCodeRef> code;
        OSStatus status = SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, std::out_ptr(code));
        if (status != errSecSuccess || !code) {
            return status;
        }
        ca::CfRef<CFDictionaryRef> info;
        status = SecCodeCopySigningInformation(code.get(), kSecCSDefaultFlags, std::out_ptr(info));
        if (status != errSecSuccess || !info) {
            return status;
        }
        const CFTypeRef raw_id = CFDictionaryGetValue(info.get(), kSecCodeInfoIdentifier);
        NSString* const _Nullable identifier = raw_id != nullptr && CFGetTypeID(raw_id) == CFStringGetTypeID() ? (__bridge NSString*)raw_id : nil;
        visitor(identifier);
        return errSecSuccess;
    }
}

extern "C" int32_t ca_process_disclaim_and_exec(NSString* executable, NSArray<NSString*>* arguments) noexcept {
    const pid_t self_pid = getpid();
    if (responsibility_get_pid_responsible_for_pid(self_pid) == self_pid) {
        return 0;
    }
    const char* const path = executable.fileSystemRepresentation;
    if (path == nullptr || path[0] == '\0') {
        return ENOENT;
    }
    posix_spawnattr_t attrs = nullptr;
    int status = posix_spawnattr_init(&attrs);
    if (status != 0) {
        return status;
    }
    struct AttrGuard {
        posix_spawnattr_t* ptr;
        ~AttrGuard() { (void)posix_spawnattr_destroy(ptr); }
    } guard{&attrs};
    status = responsibility_spawnattrs_setdisclaim(&attrs, true);
    if (status != 0) {
        return status;
    }
    status = posix_spawnattr_setflags(&attrs, POSIX_SPAWN_SETEXEC);
    if (status != 0) {
        return status;
    }
    try {
        std::vector<std::string> owned;
        owned.reserve(arguments.count);
        for (NSString* arg in arguments) {
            owned.emplace_back(arg.UTF8String);
        }
        std::vector<char*> argv;
        argv.reserve(owned.size() + 1U);
        for (std::string& arg : owned) {
            argv.push_back(arg.data());
        }
        argv.push_back(nullptr);
        return posix_spawn(nullptr, path, nullptr, &attrs, argv.data(), *_NSGetEnviron());
    } catch (...) {
        return ENOMEM;
    }
}

extern "C" pid_t ca_process_responsible_pid(pid_t pid) noexcept {
    return responsibility_get_pid_responsible_for_pid(pid);
}

extern "C" NSString* _Nullable ca_process_name(pid_t pid) noexcept {
    @autoreleasepool {
        if (NSRunningApplication* const _Nullable app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid]) {
            if (app.localizedName != nil) {
                return app.localizedName;
            }
        }
        std::array<char, 256> name{};
        if (proc_name(pid, name.data(), static_cast<std::uint32_t>(name.size())) > 0) {
            return [NSString stringWithUTF8String:name.data()];
        }
        return nil;
    }
}

extern "C" bool ca_privacy_accessibility_trusted(bool prompt) noexcept {
    const void* keys[] = {kAXTrustedCheckOptionPrompt};
    const void* values[] = {prompt ? kCFBooleanTrue : kCFBooleanFalse};
    const ca::CfRef<CFDictionaryRef> options{CFDictionaryCreate(kCFAllocatorDefault, keys, values, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)};
    return AXIsProcessTrustedWithOptions(options.get()) != 0U;
}

extern "C" OSStatus ca_osa_copy_scripting_definition(NSURL* url, void (CF_NOESCAPE ^visitor)(NSData* _Nullable data)) noexcept {
    @autoreleasepool {
        ca::CfRef<CFDataRef> definition;
        const OSAError status = OSACopyScriptingDefinitionFromURL((__bridge CFURLRef)url, 0, std::out_ptr(definition));
        if (status == noErr && definition) {
            visitor((__bridge NSData*)definition.get());
        }
        return status;
    }
}
