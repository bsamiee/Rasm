#import <AppKit/NSAlert.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSTextField.h>
#import <AppKit/NSView.h>
#import <AppKit/NSWindow.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFPreferences.h>
#include <CoreFoundation/CFRunLoop.h>
#include <CoreFoundation/CFString.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSFileManager.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSProcessInfo.h>
#import <Foundation/NSString.h>
#import <Foundation/NSThread.h>
#import <Foundation/NSUUID.h>
#import <Foundation/NSUserDefaults.h>
#import <Foundation/NSValue.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_container_properties.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <dispatch/dispatch.h>
#include <objc/message.h>

#include <algorithm>
#include <array>
#include <bit>
#include <latch>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

#include "background.h"
#import "modal_window_ordering.h"

using Catch::Matchers::IsEmpty;
using Catch::Matchers::RangeEquals;
using std::string_view_literals::operator""sv;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

struct Answer {
    id sender;
    NSModalResponse response;
    void* context;
    bool main_thread;

    auto operator==(const Answer&) const -> bool = default;
};

auto answered(id sender, NSModalResponse response, void* context) -> Answer { return {.sender = sender, .response = response, .context = context, .main_thread = NSThread.isMainThread != NO}; }

}

@interface TSTSheetDelegate : NSObject
@property (nonatomic) std::shared_ptr<std::vector<Answer>> answers;
- (void)sheetDidEnd:(id)sender returnCode:(NSInteger)response contextInfo:(void*)context;
@end

@implementation TSTSheetDelegate

- (void)sheetDidEnd:(id)sender returnCode:(NSInteger)response contextInfo:(void*)context {
    self.answers->push_back(answered(sender, response, context));
}

@end

namespace {

struct Profile {
    NSString* const directory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString* const domain = [directory stringByAppendingPathComponent:@"preferences"];
    NSString* const alerts = [directory stringByAppendingPathComponent:@"alerts.log"];
    NSUserDefaults* const process = NSUserDefaults.standardUserDefaults;

    Profile() { REQUIRE([NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:NO attributes:nil error:nil]); }

    Profile(Profile&&) = delete;
    auto operator=(Profile&&) -> Profile& = delete;

    ~Profile() {
        [[[NSUserDefaults alloc] initWithSuiteName:domain] removePersistentDomainForName:domain];
        CFPreferencesAppSynchronize((__bridge CFStringRef)domain);
        [NSFileManager.defaultManager removeItemAtPath:directory error:nil];
    }

    auto install() const -> bool { return background_install(domain.UTF8String, alerts.UTF8String); }

    auto refusals() const -> std::vector<std::string> {
        __block std::vector<std::string> lines;
        [[NSString stringWithContentsOfFile:alerts encoding:NSUTF8StringEncoding error:nil] enumerateLinesUsingBlock:^(NSString* line, BOOL*) {
            lines.emplace_back(line.UTF8String);
        }];
        return lines;
    }
};

constexpr auto holds = [](std::string_view line, std::string_view text) static { return line.contains(text); };

auto make_window(NSString* title) -> NSWindow* {
    NSWindow* const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 64, 48) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:YES];
    window.title = title;
    return window;
}

auto make_alert(NSString* message) -> NSAlert* {
    NSAlert* const alert = [NSAlert new];
    alert.messageText = message;
    return alert;
}

template <typename... Arguments>
auto send(id receiver, SEL selector, Arguments... arguments) -> void {
    std::bit_cast<void (*)(id, SEL, Arguments...)> (&objc_msgSend)(receiver, selector, arguments...);
}

auto drain_main_queue() -> bool {
    __block bool reached = false;
    dispatch_async(dispatch_get_main_queue(), ^{
        reached = true;
        CFRunLoopStop(CFRunLoopGetMain());
    });
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 2.0, 0U);
    return reached;
}

// --- [PREFERENCES]

auto current_application() -> NSString* { return (__bridge NSString*)kCFPreferencesCurrentApplication; }

auto found(NSString* key, NSString* application) -> id { return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)application)); }

auto stored(NSString* key, NSString* application) -> id {
    return CFBridgingRelease(CFPreferencesCopyValue((__bridge CFStringRef)key, (__bridge CFStringRef)application, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
}

auto stored(NSArray<NSString*>* keys, NSString* application) -> NSDictionary<NSString*, id>* {
    return CFBridgingRelease(CFPreferencesCopyMultiple((__bridge CFArrayRef)keys, (__bridge CFStringRef)application, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
}

auto store(id value, NSString* key, NSString* application) -> void {
    CFPreferencesSetValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, (__bridge CFStringRef)application, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PREFERENCES]

TEST_CASE("Malformed profile arguments change nothing and leave the first installation available", "[host]") {
    @autoreleasepool {
        const Profile profile;
        NSString* const key = NSUUID.UUID.UUIDString;
        store(@"isolated", key, profile.domain);
        std::ranges::for_each(std::array<const char*, 3>{nullptr, "", "\xC3\x28"}, [&](const char* invalid) {
            CHECK_FALSE(background_install(invalid, profile.alerts.UTF8String));
            CHECK_FALSE(background_install(profile.domain.UTF8String, invalid));
        });
        CHECK(NSUserDefaults.standardUserDefaults == profile.process);
        CHECK(found(key, current_application()) == nil);
        REQUIRE(profile.install());
        CHECK([@"isolated" isEqual:found(key, current_application())]);
    }
}

TEST_CASE("Concurrent profiles elect one owner for both defaults and refused alerts", "[host][concurrency]") {
    @autoreleasepool {
        const std::array<Profile, 2> profiles;
        std::array<bool, 2> accepted{};
        {
            std::latch start{2};
            const std::jthread worker{[&] {
                @autoreleasepool {
                    start.arrive_and_wait();
                    accepted.back() = profiles.back().install();
                }
            }};
            start.arrive_and_wait();
            accepted.front() = profiles.front().install();
        }
        REQUIRE(accepted.front() != accepted.back());
        const auto& owner = accepted.front() ? profiles.front() : profiles.back();
        const auto& other = accepted.front() ? profiles.back() : profiles.front();
        CHECK_FALSE(background_install(other.domain.UTF8String, owner.alerts.UTF8String));
        CHECK_FALSE(background_install(owner.domain.UTF8String, other.alerts.UTF8String));
        REQUIRE(owner.install());

        NSString* const key = NSUUID.UUID.UUIDString;
        [NSUserDefaults.standardUserDefaults setObject:@"owned" forKey:key];
        CHECK([@"owned" isEqual:stored(key, owner.domain)]);
        CHECK(stored(key, other.domain) == nil);
        CHECK([owner.process objectForKey:key] == nil);
        REQUIRE([make_alert(@"alert") runModal] == NSModalResponseAbort);
        CHECK_THAT(owner.refusals(), RangeEquals({"alert"sv}, holds));
        CHECK_THAT(other.refusals(), IsEmpty());
    }
}

TEST_CASE("Batch edits share the isolated domain with individual host preferences", "[host]") {
    @autoreleasepool {
        const Profile profile;
        const Profile foreign;
        REQUIRE(profile.install());
        NSString* const replaced = NSUUID.UUID.UUIDString;
        NSString* const added = NSUUID.UUID.UUIDString;
        store(@"foreign", replaced, foreign.domain);
        CFPreferencesSetAppValue((__bridge CFStringRef)replaced, CFSTR("obsolete"), kCFPreferencesCurrentApplication);
        CHECK([@"obsolete" isEqual:stored(replaced, profile.domain)]);

        CFPreferencesSetMultiple((__bridge CFDictionaryRef) @{added : @"batch"},
            (__bridge CFArrayRef) @[ replaced ],
            (__bridge CFStringRef)NSProcessInfo.processInfo.processName,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost);
        CHECK([@{added : @"batch"} isEqual:stored(@[ replaced, added ], profile.domain)]);
        store(@"private", replaced, profile.domain);
        CHECK([@{added : @"batch", replaced : @"private"} isEqual:stored(@[ replaced, added ], current_application())]);
        CHECK([@"foreign" isEqual:stored(replaced, foreign.domain)]);
        CHECK([profile.process objectForKey:replaced] == nil);
    }
}

TEST_CASE("Named Foundation writes replace and remove the isolated persistent domain", "[host]") {
    @autoreleasepool {
        const Profile profile;
        const Profile foreign;
        NSString* const application = NSUUID.UUID.UUIDString;
        NSProcessInfo* const process = NSProcessInfo.processInfo;
        NSString* const process_name = process.processName;
        process.processName = application;
        const bool installed = profile.install();
        process.processName = process_name;
        REQUIRE(installed);

        store(@"first", @"initial", profile.domain);
        store(@"foreign", @"replacement", foreign.domain);
        CHECK([@{@"initial" : @"first"} isEqual:[profile.process persistentDomainForName:application]]);
        [profile.process setPersistentDomain:@{@"replacement" : @"second"} forName:application];
        CHECK([@{@"replacement" : @"second"} isEqual:stored(@[ @"initial", @"replacement" ], profile.domain)]);
        CHECK([@"second" isEqual:[NSUserDefaults.standardUserDefaults stringForKey:@"replacement"]]);

        [profile.process removePersistentDomainForName:application];
        CHECK(stored(@"replacement", profile.domain) == nil);
        CHECK([profile.process persistentDomainForName:application] == nil);
        CHECK([@"foreign" isEqual:stored(@"replacement", foreign.domain)]);
    }
}

TEST_CASE("Host preference reads resolve the current application and its process name to the isolated domain", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(profile.install());
        store(@42, @"count", profile.domain);
        store(@YES, @"enabled", profile.domain);
        std::ranges::for_each(std::array{current_application(), NSProcessInfo.processInfo.processName}, [&](NSString* application) {
            CAPTURE(application.UTF8String);
            const auto valid = [application](auto read, CFStringRef key) {
                Boolean valid_format = 0U;
                const auto value = read(key, (__bridge CFStringRef)application, &valid_format);
                return valid_format != 0U ? std::optional{value} : std::nullopt;
            };
            NSArray<NSString*>* const keys = CFBridgingRelease(CFPreferencesCopyKeyList((__bridge CFStringRef)application, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
            CHECK([@42 isEqual:found(@"count", application)]);
            CHECK([@42 isEqual:stored(@"count", application)]);
            CHECK([@{@"count" : @42} isEqual:stored(@[ @"count" ], application)]);
            CHECK([keys containsObject:@"count"]);
            CHECK(valid(CFPreferencesGetAppIntegerValue, CFSTR("count")) == 42);
            CHECK(valid(CFPreferencesGetAppBooleanValue, CFSTR("enabled")) == Boolean{1U});
        });
    }
}

TEST_CASE("Adding a preference suite to the host makes it searchable only through the isolated domain", "[host]") {
    @autoreleasepool {
        const Profile profile;
        const Profile foreign;
        REQUIRE(profile.install());
        const auto suite = (__bridge CFStringRef)foreign.domain;
        store(@"foreign", @"key", foreign.domain);

        CFPreferencesAddSuitePreferencesToApp(kCFPreferencesCurrentApplication, suite);
        CHECK([@"foreign" isEqual:found(@"key", profile.domain)]);
        CHECK(stored(@"key", profile.domain) == nil);
        CFPreferencesRemoveSuitePreferencesFromApp((__bridge CFStringRef)NSProcessInfo.processInfo.processName, suite);
        CHECK(found(@"key", profile.domain) == nil);
        CHECK([@"foreign" isEqual:found(@"key", foreign.domain)]);
    }
}

// --- [REFUSALS]

TEST_CASE("A multiline alert cannot split a refusal or overwrite its predecessor", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(profile.install());
        std::ranges::for_each(std::array{make_alert(@"alert"), make_alert(@"next alert")}, [](NSAlert* alert) {
            alert.informativeText = @"first\rsecond\nthird\u0085fourth\u2028fifth\u2029last";
            CHECK([alert runModal] == NSModalResponseAbort);
        });
        CHECK_THAT(profile.refusals(), RangeEquals({"alert | first second third fourth fifth last"sv, "next alert | first second third fourth fifth last"sv}, holds));
    }
}

TEST_CASE("A modal window is refused with its title and every text it holds", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(profile.install());
        NSWindow* const window = make_window(@"window");
        NSView* const nested = [[NSView alloc] initWithFrame:NSZeroRect];
        [nested addSubview:[NSTextField labelWithString:@"nested label"]];
        [window.contentView addSubview:[NSTextField labelWithString:@"outer label"]];
        [window.contentView addSubview:nested];
        REQUIRE([NSApplication.sharedApplication runModalForWindow:window] == NSModalResponseAbort);
        CHECK_THAT(profile.refusals(), RangeEquals({"'window' outer label | nested label"sv}, holds));
    }
}

TEST_CASE("A refused sheet answers its caller once on the main thread and never attaches", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(profile.install());
        NSApplication* const app = NSApplication.sharedApplication;
        NSWindow* const parent = make_window(@"parent");
        NSWindow* const window = make_window(@"window with a delegate");
        NSAlert* const alert = make_alert(@"alert with a delegate");
        const auto answers = std::make_shared<std::vector<Answer>>();
        TSTSheetDelegate* const delegate = [TSTSheetDelegate new];
        delegate.answers = answers;
        const auto handler = ^(NSModalResponse response) {
            answers->push_back(answered(nil, response, nullptr));
        };
        const SEL begin_window = @selector(beginSheet:modalForWindow:modalDelegate:didEndSelector:contextInfo:);
        const SEL begin_alert = @selector(beginSheetModalForWindow:modalDelegate:didEndSelector:contextInfo:);
        const SEL ended = @selector(sheetDidEnd:returnCode:contextInfo:);
        std::array<char, 2> contexts{};
        void* const window_context = &contexts.front();
        void* const alert_context = &contexts.back();

        [parent beginSheet:make_window(@"window with a handler") completionHandler:handler];
        [parent beginCriticalSheet:make_window(@"critical window with a handler") completionHandler:handler];
        [make_alert(@"alert with a handler") beginSheetModalForWindow:parent completionHandler:handler];
        send(app, begin_window, window, parent, delegate, ended, window_context);
        send(alert, begin_alert, parent, delegate, ended, alert_context);
        [parent beginCriticalSheet:make_window(@"critical window without a handler") completionHandler:nil];
        send(app, begin_window, make_window(@"window without a delegate"), parent, id{}, ended, window_context);
        send(make_alert(@"alert without a selector"), begin_alert, parent, delegate, SEL{}, alert_context);
        CHECK_THAT(*answers, IsEmpty());
        CHECK(parent.sheets.count == 0U);

        REQUIRE(drain_main_queue());
        const Answer handled{.sender = nil, .response = NSModalResponseAbort, .context = nullptr, .main_thread = true};
        CHECK(*answers
              == std::vector{
                  handled,
                  handled,
                  handled,
                  Answer{.sender = window, .response = NSModalResponseAbort, .context = window_context, .main_thread = true},
                  Answer{.sender = alert, .response = NSModalResponseAbort, .context = alert_context, .main_thread = true}
              });
        CHECK(parent.sheets.count == 0U);
        CHECK_THAT(profile.refusals(),
            RangeEquals({"'window with a handler'"sv,
                            "'critical window with a handler'"sv,
                            "alert with a handler"sv,
                            "'window with a delegate'"sv,
                            "alert with a delegate"sv,
                            "'critical window without a handler'"sv,
                            "'window without a delegate'"sv,
                            "alert without a selector"sv},
                holds));
    }
}

TEST_CASE("Only the thread refreshing a license can suppress a modal refusal", "[host][concurrency]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(profile.install());
        NSApplication* const app = NSApplication.sharedApplication;
        NSWindow* const window = make_window(@"window");
        background_license_progress_set(1);
        CHECK([app _orderFrontModalWindow:window relativeToWindow:nil] == app);
        background_license_progress_set(0);
        CHECK_THAT(profile.refusals(), IsEmpty());

        std::jthread{[] static { background_license_progress_set(1); }}.join();
        CHECK([app _orderFrontModalWindow:window relativeToWindow:nil] == app);
        CHECK_THAT(profile.refusals(), RangeEquals({"'window'"sv}, holds));
    }
}

TEST_CASE("A request for a regular activation policy leaves the host prohibited", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(profile.install());
        NSApplication* const app = NSApplication.sharedApplication;
        CHECK_FALSE([app setActivationPolicy:NSApplicationActivationPolicyRegular]);
        CHECK(app.activationPolicy == NSApplicationActivationPolicyProhibited);
    }
}
