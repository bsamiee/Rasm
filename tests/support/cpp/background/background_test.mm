#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <AppKit/NSAlert.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSTextField.h>
#import <AppKit/NSView.h>
#import <AppKit/NSWindow.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFPreferences.h>
#include <CoreFoundation/CFString.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSCharacterSet.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSFileManager.h>
#import <Foundation/NSProcessInfo.h>
#import <Foundation/NSUUID.h>
#import <Foundation/NSUserDefaults.h>
#import <Foundation/NSValue.h>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <latch>
#include <optional>
#include <thread>

#include "background.h"
#import "background_spi.h"

namespace {

// --- [SERVICES] ------------------------------------------------------------------------

struct Profile {
    NSString* const directory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString* const domain = [directory stringByAppendingPathComponent:@"preferences"];
    NSString* const alerts = [directory stringByAppendingPathComponent:@"alerts.log"];
    NSUserDefaults* const original = NSUserDefaults.standardUserDefaults;
    NSUserDefaults* const suite = [[NSUserDefaults alloc] initWithSuiteName:domain];

    Profile() { REQUIRE([NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:NO attributes:nil error:nil]); }

    Profile(Profile&&) = delete;
    auto operator=(Profile&&) -> Profile& = delete;

    ~Profile() {
        [original removeObjectForKey:domain];
        [suite removePersistentDomainForName:domain];
        CFPreferencesAppSynchronize((__bridge CFStringRef)domain);
        [NSFileManager.defaultManager removeItemAtPath:directory error:nil];
    }

    auto log() const -> NSString* { return [NSString stringWithContentsOfFile:alerts encoding:NSUTF8StringEncoding error:nil]; }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Malformed profile arguments leave the first installation available", "[host]") {
    @autoreleasepool {
        const Profile profile;
        const std::array<const char*, 3> malformed{nullptr, "", "\xC3\x28"};
        std::ranges::for_each(malformed, [&](const char* invalid) {
            CHECK_FALSE(background_install(invalid, profile.alerts.UTF8String));
            CHECK_FALSE(background_install(profile.domain.UTF8String, invalid));
        });
        CHECK(NSUserDefaults.standardUserDefaults == profile.original);
        CHECK(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
    }
}

TEST_CASE("Concurrent profiles elect one owner for both defaults and refused alerts", "[host][concurrency]") {
    @autoreleasepool {
        const Profile first;
        const Profile second;
        std::latch start{2};
        bool accepted = false;
        std::jthread worker{[&] {
            @autoreleasepool {
                start.arrive_and_wait();
                accepted = background_install(second.domain.UTF8String, second.alerts.UTF8String);
            }
        }};
        start.arrive_and_wait();
        const bool installed = background_install(first.domain.UTF8String, first.alerts.UTF8String);
        worker.join();
        REQUIRE(installed != accepted);
        const auto& owner = installed ? first : second;
        const auto& other = installed ? second : first;
        CHECK_FALSE(background_install(other.domain.UTF8String, owner.alerts.UTF8String));
        CHECK_FALSE(background_install(owner.domain.UTF8String, other.alerts.UTF8String));
        REQUIRE(background_install(owner.domain.UTF8String, owner.alerts.UTF8String));

        [NSUserDefaults.standardUserDefaults setObject:other.domain forKey:owner.domain];
        CHECK([[owner.suite stringForKey:owner.domain] isEqualToString:other.domain]);
        CHECK([other.suite objectForKey:owner.domain] == nil);
        CHECK([owner.original objectForKey:owner.domain] == nil);
        NSAlert* const alert = [NSAlert new];
        alert.messageText = owner.domain;
        REQUIRE([alert runModal] == NSModalResponseAbort);
        CHECK([owner.log() containsString:owner.domain]);
        CHECK_FALSE([NSFileManager.defaultManager fileExistsAtPath:other.alerts]);
    }
}

TEST_CASE("Batch edits from the host share the isolated domain with individual preferences and spare unrelated applications", "[host]") {
    @autoreleasepool {
        const Profile profile;
        const Profile foreign;
        REQUIRE(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
        const auto domain = (__bridge CFStringRef)profile.domain;
        const auto application = (__bridge CFStringRef)NSProcessInfo.processInfo.processName;
        const auto user = kCFPreferencesCurrentUser;
        const auto host = kCFPreferencesAnyHost;
        CFPreferencesSetAppValue(domain, CFSTR("foreign"), (__bridge CFStringRef)foreign.domain);
        CFPreferencesSetAppValue(domain, CFSTR("obsolete"), kCFPreferencesCurrentApplication);
        const auto changes = @{foreign.domain : profile.alerts};
        const auto removed = @[ profile.domain ];
        CFPreferencesSetMultiple((__bridge CFDictionaryRef)changes, (__bridge CFArrayRef)removed, application, user, host);
        REQUIRE(CFPreferencesSynchronize(domain, user, host));
        NSDictionary<NSString*, NSString*>* const isolated = CFBridgingRelease(CFPreferencesCopyMultiple(nullptr, domain, user, host));
        CHECK(isolated[profile.domain] == nil);
        CHECK([isolated[foreign.domain] isEqualToString:profile.alerts]);
        CFPreferencesSetValue(domain, CFSTR("private"), domain, user, host);
        NSDictionary<NSString*, NSString*>* const current = CFBridgingRelease(CFPreferencesCopyMultiple((__bridge CFArrayRef)removed, kCFPreferencesCurrentApplication, user, host));
        CHECK([current[profile.domain] isEqualToString:@"private"]);
        CHECK([[foreign.suite stringForKey:profile.domain] isEqualToString:@"foreign"]);
        CHECK([profile.original objectForKey:profile.domain] == nil);
    }
}

TEST_CASE("Every preference reader resolves the host application to the isolated domain", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
        const auto domain = (__bridge CFStringRef)profile.domain;
        const auto user = kCFPreferencesCurrentUser;
        const auto any = kCFPreferencesAnyHost;
        CFPreferencesSetValue(CFSTR("count"), (__bridge CFNumberRef) @42, domain, user, any);
        CFPreferencesSetValue(CFSTR("enabled"), kCFBooleanTrue, domain, user, any);
        const std::array applications{kCFPreferencesCurrentApplication, (__bridge CFStringRef)NSProcessInfo.processInfo.processName};
        std::ranges::for_each(applications, [&](CFStringRef application) {
            CAPTURE(((__bridge NSString*)application).UTF8String);
            const auto valid = [application](auto read, CFStringRef key) {
                Boolean found = false;
                const auto value = read(key, application, &found);
                return found != 0U ? std::optional{value} : std::nullopt;
            };
            NSDictionary<NSString*, NSNumber*>* const fetched = CFBridgingRelease(CFPreferencesCopyMultiple((__bridge CFArrayRef) @[ @"count" ], application, user, any));
            NSArray<NSString*>* const keys = CFBridgingRelease(CFPreferencesCopyKeyList(application, user, any));
            CHECK([@42 isEqual:CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("count"), application))]);
            CHECK([@42 isEqual:CFBridgingRelease(CFPreferencesCopyValue(CFSTR("count"), application, user, any))]);
            CHECK([fetched[@"count"] isEqual:@42]);
            CHECK([keys containsObject:@"count"]);
            CHECK(valid(CFPreferencesGetAppIntegerValue, CFSTR("count")) == 42);
            CHECK(valid(CFPreferencesGetAppBooleanValue, CFSTR("enabled")) == Boolean{true});
        });
    }
}

TEST_CASE("A multiline alert cannot split a refusal or overwrite its predecessor", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
        NSAlert* const alert = [NSAlert new];
        const auto messages = @[ profile.domain, profile.alerts ];
        [messages enumerateObjectsUsingBlock:^(NSString* message, NSUInteger, BOOL*) {
            alert.messageText = message;
            alert.informativeText = @"first\rsecond\nthird\u0085fourth\u2028fifth\u2029last";
            CHECK([alert runModal] == NSModalResponseAbort);
        }];
        const auto lines = [profile.log() componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
        REQUIRE(lines.count == messages.count + 1U);
        CHECK([lines.lastObject isEqualToString:@""]);
        [messages enumerateObjectsUsingBlock:^(NSString* message, NSUInteger index, BOOL*) {
            CHECK([lines[index] containsString:message]);
            CHECK([lines[index] containsString:@"first second third fourth fifth last"]);
        }];
    }
}

TEST_CASE("A modal window is refused with its title and every text it holds", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
        NSApplication* const app = NSApplication.sharedApplication;
        NSWindow* const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 64, 48) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:YES];
        NSView* const nested = [[NSView alloc] initWithFrame:NSZeroRect];
        NSString* const outer = @"outer label";
        NSString* const inner = @"nested label";
        window.title = profile.domain;
        [nested addSubview:[NSTextField labelWithString:inner]];
        [window.contentView addSubview:[NSTextField labelWithString:outer]];
        [window.contentView addSubview:nested];
        REQUIRE([app runModalForWindow:window] == NSModalResponseAbort);
        CHECK([profile.log() containsString:window.title]);
        CHECK([profile.log() containsString:outer]);
        CHECK([profile.log() containsString:inner]);
    }
}

TEST_CASE("Only the thread refreshing a license can suppress a modal refusal", "[host][concurrency]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
        NSApplication* const app = NSApplication.sharedApplication;
        NSWindow* const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 64, 48) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:YES];
        window.title = profile.domain;
        background_license_progress_set(1);
        [app _orderFrontModalWindow:window relativeToWindow:nil];
        background_license_progress_set(0);
        REQUIRE_FALSE([NSFileManager.defaultManager fileExistsAtPath:profile.alerts]);

        std::latch enabled{1};
        std::latch observed{1};
        const std::jthread worker{[&] {
            background_license_progress_set(1);
            enabled.count_down();
            observed.wait();
            background_license_progress_set(0);
        }};
        enabled.wait();
        [app _orderFrontModalWindow:window relativeToWindow:nil];
        observed.count_down();
        CHECK([profile.log() containsString:window.title]);
    }
}

TEST_CASE("A request for a regular activation policy leaves the host prohibited", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
        NSApplication* const app = NSApplication.sharedApplication;
        CHECK_FALSE([app setActivationPolicy:NSApplicationActivationPolicyRegular]);
        CHECK(app.activationPolicy == NSApplicationActivationPolicyProhibited);
    }
}
