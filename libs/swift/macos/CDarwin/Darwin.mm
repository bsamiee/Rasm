#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <crt_externs.h>
#include <libproc.h>
#include <spawn.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

#include "CDarwin.h"

// --- [SPI] -----------------------------------------------------------------------------

extern "C" {
pid_t responsibility_get_pid_responsible_for_pid(pid_t process);
int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t _Nullable* _Nonnull attributes, bool disclaim);
}

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct CfDeleter {
    auto operator()(CFTypeRef ref) const noexcept -> void { CFRelease(ref); }
};

template <typename Ref>
using CfRef = std::unique_ptr<std::remove_pointer_t<Ref>, CfDeleter>;

struct SpawnAttributesDeleter {
    auto operator()(posix_spawnattr_t attributes) const noexcept -> void { posix_spawnattr_destroy(&attributes); }
};

using SpawnAttributes = std::unique_ptr<std::remove_pointer_t<posix_spawnattr_t>, SpawnAttributesDeleter>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Ref>
auto copied(auto copy, auto... leading) noexcept -> std::expected<CfRef<Ref>, OSStatus> {
    CfRef<Ref> value;
    const OSStatus status = copy(leading..., std::out_ptr(value));
    return status != errSecSuccess ? std::unexpected{status} : value ? std::expected<CfRef<Ref>, OSStatus>{std::move(value)} : std::unexpected{errSecCSUnsigned};
}

template <typename Ref>
auto typed_value(CFDictionaryRef dictionary, CFStringRef key, CFTypeID type) noexcept -> Ref _Nullable {
    const CFTypeRef _Nullable value = CFDictionaryGetValue(dictionary, key);
    return value != nullptr && CFGetTypeID(value) == type ? static_cast<Ref>(value) : nullptr;
}

auto disclaimed_exec_attributes() noexcept -> std::expected<SpawnAttributes, int> {
    SpawnAttributes attributes;
    const int initialized = posix_spawnattr_init(std::out_ptr(attributes));
    const int disclaimed = initialized != 0 ? initialized : responsibility_spawnattrs_setdisclaim(std::inout_ptr(attributes), true);
    const int status = disclaimed != 0 ? disclaimed : posix_spawnattr_setflags(std::inout_ptr(attributes), POSIX_SPAWN_SETEXEC);
    return status == 0 ? std::expected<SpawnAttributes, int>{std::move(attributes)} : std::unexpected{status};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [CODE_SIGNING]

extern "C" OSStatus cd_code_self_signature(void(CF_NOESCAPE ^ visitor)(NSData* requirement, NSData* unique)) noexcept {
    @autoreleasepool {
        const auto code = copied<SecCodeRef>(SecCodeCopySelf, kSecCSDefaultFlags);
        const auto requirement = code.and_then([](const CfRef<SecCodeRef>& running) noexcept { return copied<SecRequirementRef>(SecCodeCopyDesignatedRequirement, running.get(), kSecCSDefaultFlags); })
                                     .and_then([](const CfRef<SecRequirementRef>& designated) noexcept { return copied<CFDataRef>(SecRequirementCopyData, designated.get(), kSecCSDefaultFlags); });
        const auto info = code.and_then([](const CfRef<SecCodeRef>& running) noexcept { return copied<CFDictionaryRef>(SecCodeCopySigningInformation, running.get(), kSecCSDefaultFlags); });
        const CFDataRef _Nullable unique = info ? typed_value<CFDataRef>(info->get(), kSecCodeInfoUnique, CFDataGetTypeID()) : nullptr;
        if (!requirement || !info || unique == nullptr) {
            return !requirement ? requirement.error() : !info ? info.error() : errSecCSUnsigned;
        }
        visitor((__bridge NSData*)requirement->get(), (__bridge NSData*)unique);
        return errSecSuccess;
    }
}

extern "C" OSStatus cd_code_static_identifier(NSURL* url, void(CF_NOESCAPE ^ visitor)(NSString* _Nullable identifier)) noexcept {
    @autoreleasepool {
        return copied<SecStaticCodeRef>(SecStaticCodeCreateWithPath, (__bridge CFURLRef)url, kSecCSDefaultFlags)
            .and_then([](const CfRef<SecStaticCodeRef>& code) noexcept { return copied<CFDictionaryRef>(SecCodeCopySigningInformation, code.get(), kSecCSDefaultFlags); })
            .transform([visitor](const CfRef<CFDictionaryRef>& info) noexcept { visitor((__bridge NSString*)typed_value<CFStringRef>(info.get(), kSecCodeInfoIdentifier, CFStringGetTypeID())); })
            .error_or(errSecSuccess);
    }
}

// --- [PROCESS]

extern "C" int32_t cd_process_disclaim_and_exec(NSString* executable, NSArray<NSString*>* arguments) noexcept {
    @autoreleasepool {
        const pid_t self_pid = getpid();
        if (responsibility_get_pid_responsible_for_pid(self_pid) == self_pid) {
            return 0;
        }
        const char* const path = executable.fileSystemRepresentation;
        if (path == nullptr || path[0] == '\0') {
            return ENOENT;
        }
        auto attributes = disclaimed_exec_attributes();
        const auto texts =
            std::views::iota(NSUInteger{0U}, arguments.count) | std::views::transform([arguments](NSUInteger index) noexcept { return arguments[index].UTF8String; }) | std::ranges::to<std::vector>();
        if (!attributes || std::ranges::contains(texts, nullptr)) {
            return attributes ? EINVAL : attributes.error();
        }
        auto words = texts.empty() ? std::vector{std::string{path}} : texts | std::views::transform([](const char* text) { return std::string{text}; }) | std::ranges::to<std::vector>();
        auto argv = words | std::views::transform([](std::string& word) noexcept { return word.data(); }) | std::ranges::to<std::vector>();
        argv.push_back(nullptr);
        return posix_spawn(nullptr, path, nullptr, std::inout_ptr(*attributes), argv.data(), *_NSGetEnviron());
    }
}

extern "C" pid_t cd_process_responsible_pid(pid_t pid) noexcept { return responsibility_get_pid_responsible_for_pid(pid); }

extern "C" NSString* _Nullable cd_process_name(pid_t pid) noexcept {
    @autoreleasepool {
        if (NSString* const _Nullable localized = [NSRunningApplication runningApplicationWithProcessIdentifier:pid].localizedName) {
            return localized;
        }
        std::array<char, 256> name{};
        const int length = proc_name(pid, name.data(), static_cast<std::uint32_t>(name.size()));
        return length > 0 && std::cmp_less_equal(length, name.size()) ? [[NSString alloc] initWithBytes:name.data() length:static_cast<NSUInteger>(length) encoding:NSUTF8StringEncoding] : nil;
    }
}

// --- [PRIVACY]

extern "C" bool cd_privacy_accessibility_trusted(bool prompt) noexcept {
    @autoreleasepool {
        return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{(__bridge NSString*)kAXTrustedCheckOptionPrompt : @(prompt)}) != 0U;
    }
}

// --- [SCRIPTING]

extern "C" OSStatus cd_osa_copy_scripting_definition(NSURL* url, void(CF_NOESCAPE ^ visitor)(NSData* data)) noexcept {
    @autoreleasepool {
        CfRef<CFDataRef> definition;
        const OSAError status = OSACopyScriptingDefinitionFromURL((__bridge CFURLRef)url, 0, std::out_ptr(definition));
        if (status == noErr && definition) {
            visitor((__bridge NSData*)definition.get());
        }
        return status;
    }
}
