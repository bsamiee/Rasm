#import <AppKit/NSAlert.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSTextField.h>
#import <AppKit/NSView.h>
#import <AppKit/NSWindow.h>
#include <CoreFoundation/CFPreferences.h>
#include <CoreFoundation/CFRunLoop.h>
#include <CoreFoundation/CFString.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSFileManager.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSProcessInfo.h>
#import <Foundation/NSString.h>
#import <Foundation/NSThread.h>
#import <Foundation/NSUUID.h>
#import <Foundation/NSUserDefaults.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_container_properties.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <dispatch/dispatch.h>
#include <objc/message.h>

#include <array>
#include <bit>
#include <memory>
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
    bool main_thread{NSThread.isMainThread != NO};

    auto operator==(const Answer&) const -> bool = default;
};

}

@interface TSTSheetDelegate : NSObject
@property (nonatomic) std::shared_ptr<std::vector<Answer>> answers;
- (void)sheetDidEnd:(id)sender returnCode:(NSInteger)response contextInfo:(void*)context;
@end

@implementation TSTSheetDelegate

- (void)sheetDidEnd:(id)sender returnCode:(NSInteger)response contextInfo:(void*)context {
    self.answers->push_back({.sender = sender, .response = response, .context = context});
}

@end

namespace {

struct Profile {
    NSString* const directory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString* const domain = [directory stringByAppendingPathComponent:@"preferences"];
    NSString* const alerts = [directory stringByAppendingPathComponent:@"alerts.log"];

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

auto stored(NSString* key, NSString* application) -> id {
    return CFBridgingRelease(CFPreferencesCopyValue((__bridge CFStringRef)key, (__bridge CFStringRef)application, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("What the host stores and reads for itself, by any name and interface, stays in the profile", "[host]") {
    @autoreleasepool {
        const Profile profile;
        const Profile foreign;
        NSString* const process = NSProcessInfo.processInfo.processName;
        NSUserDefaults* const before = NSUserDefaults.standardUserDefaults;
        REQUIRE(profile.install());

        CFPreferencesSetAppValue(CFSTR("application"), CFSTR("current"), kCFPreferencesCurrentApplication);
        CFPreferencesSetMultiple((__bridge CFDictionaryRef) @{@"process" : @"named"}, nullptr, (__bridge CFStringRef)process, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        [NSUserDefaults.standardUserDefaults setObject:@"standard" forKey:@"defaults"];
        CHECK([@"current" isEqual:stored(@"application", profile.domain)]);
        CHECK([@"named" isEqual:stored(@"process", profile.domain)]);
        CHECK([@"standard" isEqual:stored(@"defaults", profile.domain)]);
        CHECK([@"named" isEqual:CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("process"), kCFPreferencesCurrentApplication))]);
        CHECK([before objectForKey:@"defaults"] == nil);

        CFPreferencesSetValue(CFSTR("application"), CFSTR("foreign"), (__bridge CFStringRef)foreign.domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        [before setPersistentDomain:@{@"persistent" : @"replaced"} forName:process];
        CHECK([@{@"persistent" : @"replaced"} isEqual:[before persistentDomainForName:process]]);
        CHECK([@"replaced" isEqual:stored(@"persistent", profile.domain)]);
        CHECK(stored(@"application", profile.domain) == nil);
        [before removePersistentDomainForName:process];
        CHECK(stored(@"persistent", profile.domain) == nil);
        CHECK([@"foreign" isEqual:stored(@"application", foreign.domain)]);
    }
}

TEST_CASE("Each refused alert or modal window is one line of the log, with its title and every text it holds", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(profile.install());
        NSAlert* const alert = make_alert(@"alert");
        alert.informativeText = @"first\rsecond\nthird\u0085fourth\u2028fifth\u2029last";
        CHECK([alert runModal] == NSModalResponseAbort);
        NSWindow* const window = make_window(@"window");
        NSView* const nested = [[NSView alloc] initWithFrame:NSZeroRect];
        [nested addSubview:[NSTextField labelWithString:@"nested label"]];
        [window.contentView addSubview:[NSTextField labelWithString:@"outer label"]];
        [window.contentView addSubview:nested];
        CHECK([NSApplication.sharedApplication runModalForWindow:window] == NSModalResponseAbort);
        CHECK_THAT(profile.refusals(), RangeEquals({"alert | first second third fourth fifth last"sv, "'window' outer label | nested label"sv}, holds));
    }
}

TEST_CASE("A refused sheet answers its caller once on the main thread and never attaches", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(profile.install());
        NSWindow* const parent = make_window(@"parent");
        NSWindow* const window = make_window(@"window with a delegate");
        NSAlert* const alert = make_alert(@"alert with a delegate");
        const auto answers = std::make_shared<std::vector<Answer>>();
        TSTSheetDelegate* const delegate = [TSTSheetDelegate new];
        delegate.answers = answers;
        const auto handler = ^(NSModalResponse response) {
            answers->push_back({.sender = nil, .response = response, .context = nullptr});
        };
        const SEL ended = @selector(sheetDidEnd:returnCode:contextInfo:);
        std::array<char, 2> contexts{};
        void* const window_context = &contexts.front();
        void* const alert_context = &contexts.back();

        [parent beginSheet:make_window(@"window with a handler") completionHandler:handler];
        [parent beginCriticalSheet:make_window(@"critical window with a handler") completionHandler:handler];
        [make_alert(@"alert with a handler") beginSheetModalForWindow:parent completionHandler:handler];
        send(NSApplication.sharedApplication, @selector(beginSheet:modalForWindow:modalDelegate:didEndSelector:contextInfo:), window, parent, delegate, ended, window_context);
        send(alert, @selector(beginSheetModalForWindow:modalDelegate:didEndSelector:contextInfo:), parent, delegate, ended, alert_context);
        [parent beginSheet:make_window(@"window nobody awaits") completionHandler:nil];
        CHECK_THAT(*answers, IsEmpty());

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
        CHECK(profile.refusals().size() == 6U);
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
