#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <AppKit/NSAlert.h>
#include <CoreFoundation/CFPreferences.h>
#include <CoreFoundation/CFString.h>
#import <Foundation/NSData.h>
#import <Foundation/NSFileManager.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSUUID.h>
#import <Foundation/NSUserDefaults.h>
#include <catch2/catch_test_macros.hpp>

#include <latch>
#include <stop_token>
#include <thread>

#include "background.h"
#import "background_spi.h"

// --- [SERVICES] ------------------------------------------------------------------------

extern "C" auto rasm_background_test_defaults_read() -> NSUserDefaults*;

extern "C" auto rasm_background_test_defaults_read() -> NSUserDefaults* { return NSUserDefaults.standardUserDefaults; }

namespace {

struct Profile {
    NSString* const directory = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"org.rasm.background-tests." stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString* const domain = [directory stringByAppendingPathComponent:@"preferences"];
    NSString* const alerts = [directory stringByAppendingPathComponent:@"alerts.log"];
    NSUserDefaults* const original = rasm_background_test_defaults_read();
    NSUserDefaults* const suite = [[NSUserDefaults alloc] initWithSuiteName:domain];

    const bool ready = [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:NO attributes:nil error:nil] &&
                       [NSFileManager.defaultManager createFileAtPath:alerts contents:NSData.data attributes:nil];

    Profile() = default;

    ~Profile() {
        if ([original objectForKey:domain] != nil) {
            [original removeObjectForKey:domain];
        }
        [suite removePersistentDomainForName:domain];
        CFPreferencesAppSynchronize((__bridge CFStringRef)domain);
        [NSFileManager.defaultManager removeItemAtPath:directory error:nil];
    }

    Profile(Profile&&) = delete;
    auto operator=(Profile&&) -> Profile& = delete;

    auto install() const -> bool { return rasm_background_install(domain.UTF8String, alerts.UTF8String); }

    auto log() const -> NSString* { return [NSString stringWithContentsOfFile:alerts encoding:NSUTF8StringEncoding error:nil]; }
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

TEST_CASE("Null or empty configuration is refused without consuming the first background installation", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(profile.ready);
        CHECK_FALSE(rasm_background_install(nullptr, profile.alerts.UTF8String));
        CHECK_FALSE(rasm_background_install(profile.domain.UTF8String, nullptr));
        CHECK_FALSE(rasm_background_install(nullptr, nullptr));
        CHECK_FALSE(rasm_background_install("", profile.alerts.UTF8String));
        CHECK_FALSE(rasm_background_install(profile.domain.UTF8String, ""));
        REQUIRE(profile.install());
        [rasm_background_test_defaults_read() setInteger:37 forKey:profile.domain];
        CHECK([profile.suite integerForKey:profile.domain] == 37);
        CHECK([profile.original objectForKey:profile.domain] == nil);
    }
}

TEST_CASE("Concurrent first installations and later repetitions preserve isolated preferences and modal refusal", "[host][concurrency]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(profile.ready);
        std::latch start{2};
        bool installed = false;
        std::jthread worker{[&] {
            @autoreleasepool {
                start.count_down();
                start.wait();
                installed = profile.install();
            }
        }};
        start.count_down();
        start.wait();
        const bool main_installed = profile.install();
        worker.join();
        REQUIRE(main_installed);
        REQUIRE(installed);
        [rasm_background_test_defaults_read() setInteger:37 forKey:profile.domain];
        REQUIRE([profile.suite integerForKey:profile.domain] == 37);
        REQUIRE([profile.original objectForKey:profile.domain] == nil);
        const auto key = (__bridge CFStringRef)profile.domain;
        CFPreferencesSetAppValue(key, CFSTR("core foundation preference"), kCFPreferencesCurrentApplication);
        const auto redirected = (__bridge_transfer NSObject*)CFPreferencesCopyAppValue(key, (__bridge CFStringRef)profile.domain);
        REQUIRE([redirected isEqual:@"core foundation preference"]);
        REQUIRE([profile.original objectForKey:profile.domain] == nil);
        REQUIRE([NSFileManager.defaultManager removeItemAtPath:profile.alerts error:nil]);
        NSAlert* const alert = [[NSAlert alloc] init];
        alert.messageText = profile.domain;
        REQUIRE([alert runModal] == NSModalResponseAbort);
        REQUIRE([profile.log() containsString:alert.messageText]);

        REQUIRE(profile.install());
        [rasm_background_test_defaults_read() setInteger:91 forKey:profile.domain];
        REQUIRE([profile.suite integerForKey:profile.domain] == 91);
        REQUIRE([profile.original objectForKey:profile.domain] == nil);
        alert.messageText = [profile.alerts stringByAppendingString:@"\nsecond line"];
        CHECK([alert runModal] == NSModalResponseAbort);
        NSString* const recorded = profile.log();
        CHECK([recorded containsString:profile.domain]);
        CHECK([recorded containsString:[profile.alerts stringByAppendingString:@" second line"]]);
        CHECK_FALSE([recorded containsString:alert.messageText]);
    }
}

TEST_CASE("A conflicting background configuration cannot replace the active suite or alert destination", "[host]") {
    @autoreleasepool {
        const Profile initial;
        const Profile conflicting;
        REQUIRE(initial.ready);
        REQUIRE(conflicting.ready);
        REQUIRE(initial.install());
        REQUIRE_FALSE(rasm_background_install(initial.domain.UTF8String, conflicting.alerts.UTF8String));
        REQUIRE_FALSE(rasm_background_install(conflicting.domain.UTF8String, initial.alerts.UTF8String));
        [rasm_background_test_defaults_read() setInteger:53 forKey:initial.domain];
        CHECK([initial.suite integerForKey:initial.domain] == 53);
        CHECK([conflicting.suite objectForKey:initial.domain] == nil);
        NSAlert* const alert = [[NSAlert alloc] init];
        alert.messageText = initial.domain;
        REQUIRE([alert runModal] == NSModalResponseAbort);
        CHECK([initial.log() containsString:alert.messageText]);
        CHECK([conflicting.log() isEqualToString:@""]);
    }
}

TEST_CASE("License progress affects modal refusal only on the thread that enables it", "[host][concurrency]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(profile.ready);
        REQUIRE(profile.install());
        NSApplication* const app = NSApplication.sharedApplication;
        NSWindow* const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 64, 48) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:YES];
        window.title = profile.domain;
        rasm_background_license_progress_set(1);
        [app _orderFrontModalWindow:window relativeToWindow:nil];
        rasm_background_license_progress_set(0);
        REQUIRE([profile.log() isEqualToString:@""]);

        std::latch enabled{1};
        std::latch observed{1};
        std::jthread worker{[&](std::stop_token stop) {
            const std::stop_callback release{stop, [&] { observed.count_down(); }};
            rasm_background_license_progress_set(1);
            enabled.count_down();
            observed.wait();
            rasm_background_license_progress_set(0);
        }};
        enabled.wait();
        [app _orderFrontModalWindow:window relativeToWindow:nil];
        NSString* const recorded = profile.log();
        worker.request_stop();
        worker.join();
        CHECK([recorded containsString:@"modal session refused:"]);
        CHECK([recorded containsString:window.title]);
    }
}
