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

#include <array>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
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

// --- [SERVICES] ------------------------------------------------------------------------

class SpawnAttributes {
public:
    static auto create_disclaimed_exec() noexcept -> std::expected<SpawnAttributes, int> {
        posix_spawnattr_t raw = nullptr;
        int status = posix_spawnattr_init(&raw);
        if (status != 0) {
            return std::unexpected{status};
        }
        SpawnAttributes attributes{raw};
        status = responsibility_spawnattrs_setdisclaim(&attributes.attrs_, true);
        if (status != 0) {
            return std::unexpected{status};
        }
        status = posix_spawnattr_setflags(&attributes.attrs_, POSIX_SPAWN_SETEXEC);
        if (status != 0) {
            return std::unexpected{status};
        }
        return attributes;
    }

    SpawnAttributes(const SpawnAttributes&) = delete("owns posix_spawnattr_t");
    auto operator=(const SpawnAttributes&) -> SpawnAttributes& = delete("owns posix_spawnattr_t");
    auto operator=(SpawnAttributes&&) -> SpawnAttributes& = delete("spawn attributes are not reassigned");

    SpawnAttributes(SpawnAttributes&& other) noexcept
        : attrs_{std::exchange(other.attrs_, nullptr)} {}

    ~SpawnAttributes() {
        if (attrs_ != nullptr) {
            const int _ = posix_spawnattr_destroy(&attrs_);
        }
    }

    auto raw() noexcept -> posix_spawnattr_t* { return &attrs_; }

private:
    explicit SpawnAttributes(posix_spawnattr_t attrs) noexcept
        : attrs_{attrs} {}

    posix_spawnattr_t attrs_ = nullptr;
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [CODE_SIGNING]

extern "C" OSStatus cd_code_self_signature(void(CF_NOESCAPE ^ visitor)(NSData* requirement, NSData* unique)) noexcept {
    @autoreleasepool {
        CfRef<SecCodeRef> running;
        OSStatus status = SecCodeCopySelf(kSecCSDefaultFlags, std::out_ptr(running));
        if (status != errSecSuccess || !running) {
            return status == errSecSuccess ? errSecCSUnsigned : status;
        }
        CfRef<SecStaticCodeRef> static_code;
        status = SecCodeCopyStaticCode(running.get(), kSecCSDefaultFlags, std::out_ptr(static_code));
        if (status != errSecSuccess || !static_code) {
            return status == errSecSuccess ? errSecCSUnsigned : status;
        }
        CfRef<SecRequirementRef> designated;
        status = SecCodeCopyDesignatedRequirement(static_code.get(), kSecCSDefaultFlags, std::out_ptr(designated));
        if (status != errSecSuccess || !designated) {
            return status == errSecSuccess ? errSecCSUnsigned : status;
        }
        CfRef<CFDataRef> requirement;
        status = SecRequirementCopyData(designated.get(), kSecCSDefaultFlags, std::out_ptr(requirement));
        if (status != errSecSuccess || !requirement) {
            return status == errSecSuccess ? errSecCSUnsigned : status;
        }
        CfRef<CFDictionaryRef> info;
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

extern "C" OSStatus cd_code_static_identifier(NSURL* url, void(CF_NOESCAPE ^ visitor)(NSString* _Nullable identifier)) noexcept {
    @autoreleasepool {
        CfRef<SecStaticCodeRef> code;
        OSStatus status = SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, std::out_ptr(code));
        if (status != errSecSuccess || !code) {
            return status == errSecSuccess ? errSecCSUnsigned : status;
        }
        CfRef<CFDictionaryRef> info;
        status = SecCodeCopySigningInformation(code.get(), kSecCSDefaultFlags, std::out_ptr(info));
        if (status != errSecSuccess || !info) {
            return status == errSecSuccess ? errSecCSUnsigned : status;
        }
        const CFTypeRef raw_id = CFDictionaryGetValue(info.get(), kSecCodeInfoIdentifier);
        NSString* const _Nullable identifier = raw_id != nullptr && CFGetTypeID(raw_id) == CFStringGetTypeID() ? (__bridge NSString*)raw_id : nil;
        visitor(identifier);
        return errSecSuccess;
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
        auto attrs = SpawnAttributes::create_disclaimed_exec();
        if (!attrs) {
            return attrs.error();
        }
        std::vector<std::size_t> offsets;
        std::string storage;
        if (arguments.count == 0U) {
            offsets.push_back(0U);
            storage.append(path);
            storage.push_back('\0');
        } else {
            offsets.reserve(arguments.count);
            for (NSString* arg in arguments) {
                const char* const _Nullable utf8 = arg.UTF8String;
                if (utf8 == nullptr) {
                    return EINVAL;
                }
                const char* const nonnull_utf8 = utf8;
                offsets.push_back(storage.size());
                storage.append(nonnull_utf8);
                storage.push_back('\0');
            }
        }
        std::vector<char*> argv;
        argv.reserve(offsets.size() + 1U);
        char* const base = storage.data();
#pragma clang unsafe_buffer_usage begin
        for (const std::size_t offset : offsets) {
            argv.push_back(base + offset);
        }
#pragma clang unsafe_buffer_usage end
        argv.push_back(nullptr);
        return posix_spawn(nullptr, path, nullptr, attrs->raw(), argv.data(), *_NSGetEnviron());
    }
}

extern "C" pid_t cd_process_responsible_pid(pid_t pid) noexcept { return responsibility_get_pid_responsible_for_pid(pid); }

extern "C" NSString* _Nullable cd_process_name(pid_t pid) noexcept {
    @autoreleasepool {
        if (NSRunningApplication* const _Nullable app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid]) {
            if (app.localizedName != nil) {
                return app.localizedName;
            }
        }
        std::array<char, 256> name{};
        const int length = proc_name(pid, name.data(), static_cast<std::uint32_t>(name.size()));
        if (length > 0 && static_cast<std::size_t>(length) <= name.size()) {
            return [[NSString alloc] initWithBytes:name.data() length:static_cast<NSUInteger>(length) encoding:NSUTF8StringEncoding];
        }
        return nil;
    }
}

// --- [PRIVACY]

extern "C" bool cd_privacy_accessibility_trusted(bool prompt) noexcept {
    if (!prompt) {
        return AXIsProcessTrusted() != 0U;
    }
    std::array<const void*, 1> keys{kAXTrustedCheckOptionPrompt};
    std::array<const void*, 1> values{kCFBooleanTrue};
    const CfRef<CFDictionaryRef> options{CFDictionaryCreate(kCFAllocatorDefault, keys.data(), values.data(), 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)};
    return AXIsProcessTrustedWithOptions(options.get()) != 0U;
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
