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
#import <Foundation/NSCharacterSet.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSFileManager.h>
#import <Foundation/NSNotification.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSProcessInfo.h>
#import <Foundation/NSThread.h>
#import <Foundation/NSUUID.h>
#import <Foundation/NSUserDefaults.h>
#import <Foundation/NSValue.h>
#include <catch2/catch_test_macros.hpp>
#include <dispatch/dispatch.h>
#include <objc/message.h>

#include <algorithm>
#include <array>
#include <bit>
#include <latch>
#include <memory>
#include <mutex>
#include <optional>
#include <stop_token>
#include <thread>
#include <vector>

#include "background.h"
#import "modal_window_ordering.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto begin_legacy_sheet(NSApplication* app, NSWindow* sheet, NSWindow* parent, id delegate, SEL completion, std::optional<char&> context) -> void {
    std::bit_cast<void (*)(NSApplication*, SEL, NSWindow*, NSWindow*, id, SEL, void*)> (&objc_msgSend)(
        app, @selector(beginSheet:modalForWindow:modalDelegate:didEndSelector:contextInfo:), sheet, parent, delegate, completion, context ? &*context : nullptr);
}

auto begin_legacy_sheet(NSAlert* alert, NSWindow* parent, id delegate, SEL completion, std::optional<char&> context) -> void {
    std::bit_cast<void (*)(NSAlert*, SEL, NSWindow*, id, SEL, void*)> (&objc_msgSend)(
        alert, @selector(beginSheetModalForWindow:modalDelegate:didEndSelector:contextInfo:), parent, delegate, completion, context ? &*context : nullptr);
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

}

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

struct Sheet_reply {
    id sender;
    NSModalResponse response;
    void* context;
    bool main_thread;

    auto operator==(const Sheet_reply&) const -> bool = default;
};

struct Sheet_replies {
    std::mutex mutex;
    std::vector<Sheet_reply> values;
};

}

@interface TSTSheetDelegate : NSObject
- (void)sheetDidEnd:(id)sender returnCode:(NSInteger)response contextInfo:(void*)context;
- (std::vector<Sheet_reply>)replies;
@end

@interface TSTSheetDelegate ()
@property (nonatomic) std::shared_ptr<Sheet_replies> observation;
@end

@implementation TSTSheetDelegate

- (instancetype)init {
    self = [super init];
    self.observation = self != nil ? std::make_shared<Sheet_replies>() : nullptr;
    return self;
}

- (void)sheetDidEnd:(id)sender returnCode:(NSInteger)response contextInfo:(void*)context {
    const auto observation = self.observation;
    const std::scoped_lock lock{observation->mutex};
    observation->values.emplace_back(sender, response, context, NSThread.isMainThread != NO);
}

- (std::vector<Sheet_reply>)replies {
    const auto observation = self.observation;
    const std::scoped_lock lock{observation->mutex};
    return observation->values;
}

@end

namespace {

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
        [suite removePersistentDomainForName:domain];
        CFPreferencesAppSynchronize((__bridge CFStringRef)domain);
        [NSFileManager.defaultManager removeItemAtPath:directory error:nil];
    }

    auto log() const -> NSString* { return [NSString stringWithContentsOfFile:alerts encoding:NSUTF8StringEncoding error:nil]; }
};

auto make_window() -> NSWindow* { return [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 64, 48) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:YES]; }

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PREFERENCES]

TEST_CASE("Malformed profile arguments leave the first installation available", "[host]") {
    @autoreleasepool {
        const Profile profile;
        const Profile original;
        const auto domain = (__bridge CFStringRef)profile.domain;
        const auto foreign = (__bridge CFStringRef)original.domain;
        CFPreferencesSetAppValue(CFSTR("value"), (__bridge CFStringRef)original.directory, foreign);
        NSObject* const process_value = CFBridgingRelease(CFPreferencesCopyAppValue(domain, kCFPreferencesCurrentApplication));
        const std::array<const char*, 3> malformed{nullptr, "", "\xC3\x28"};
        std::ranges::for_each(malformed, [&](const char* invalid) {
            CHECK_FALSE(background_install(invalid, profile.alerts.UTF8String));
            CHECK_FALSE(background_install(profile.domain.UTF8String, invalid));
        });
        CHECK(NSUserDefaults.standardUserDefaults == profile.original);
        NSObject* const still_process = CFBridgingRelease(CFPreferencesCopyAppValue(domain, kCFPreferencesCurrentApplication));
        CHECK((still_process == process_value || [still_process isEqual:process_value]));
        CHECK([original.directory isEqual:CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("value"), foreign))]);
        CHECK(CFBridgingRelease(CFPreferencesCopyAppValue(domain, domain)) == nil);
        CFPreferencesSetAppValue(domain, (__bridge CFStringRef)profile.alerts, domain);
        REQUIRE(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
        CHECK([profile.alerts isEqual:CFBridgingRelease(CFPreferencesCopyAppValue(domain, kCFPreferencesCurrentApplication))]);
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

TEST_CASE("Batch edits share the isolated domain with individual host preferences", "[host]") {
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
        CHECK([@"obsolete" isEqual:CFBridgingRelease(CFPreferencesCopyValue(domain, domain, user, host))]);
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

TEST_CASE("Named Foundation writes replace and remove the isolated persistent domain", "[host]") {
    @autoreleasepool {
        const Profile profile;
        const Profile unrelated;
        NSString* const application = [profile.directory stringByAppendingPathComponent:@"application"];
        NSProcessInfo* const process = NSProcessInfo.processInfo;
        NSString* const process_name = process.processName;
        process.processName = application;
        const bool installed = background_install(profile.domain.UTF8String, profile.alerts.UTF8String);
        process.processName = process_name;
        REQUIRE(installed);

        const auto domain = (__bridge CFStringRef)profile.domain;
        const auto other_domain = (__bridge CFStringRef)unrelated.domain;
        const auto user = kCFPreferencesCurrentUser;
        const auto host = kCFPreferencesAnyHost;
        const auto initial = @{profile.domain : profile.directory};
        const auto replacement = @{profile.alerts : unrelated.alerts};
        CFPreferencesSetMultiple((__bridge CFDictionaryRef)initial, nullptr, domain, user, host);
        CFPreferencesSetValue((__bridge CFStringRef)profile.alerts, (__bridge CFStringRef)unrelated.directory, other_domain, user, host);

        CHECK([[profile.original persistentDomainForName:application] isEqualToDictionary:initial]);
        [profile.original setPersistentDomain:replacement forName:application];
        NSDictionary<NSString*, id>* const stored = CFBridgingRelease(CFPreferencesCopyMultiple(nullptr, domain, user, host));
        CHECK([stored isEqualToDictionary:replacement]);
        CHECK([[NSUserDefaults.standardUserDefaults stringForKey:profile.alerts] isEqualToString:unrelated.alerts]);

        [profile.original removePersistentDomainForName:application];
        CHECK(CFBridgingRelease(CFPreferencesCopyValue((__bridge CFStringRef)profile.alerts, domain, user, host)) == nil);
        CHECK([profile.original persistentDomainForName:application] == nil);
        CHECK([unrelated.directory isEqual:CFBridgingRelease(CFPreferencesCopyValue((__bridge CFStringRef)profile.alerts, other_domain, user, host))]);
    }
}

TEST_CASE("Host preference reads resolve the current application and its process name to the isolated domain", "[host]") {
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

TEST_CASE("Adding a preference suite to the host makes it searchable only through the isolated domain", "[host]") {
    @autoreleasepool {
        const Profile profile;
        const Profile foreign;
        REQUIRE(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
        const auto domain = (__bridge CFStringRef)profile.domain;
        const auto suite = (__bridge CFStringRef)foreign.domain;
        const auto key = (__bridge CFStringRef)profile.alerts;
        CFPreferencesSetAppValue(key, suite, suite);

        CFPreferencesAddSuitePreferencesToApp(kCFPreferencesCurrentApplication, suite);
        CHECK([foreign.domain isEqual:CFBridgingRelease(CFPreferencesCopyAppValue(key, domain))]);
        CHECK(CFBridgingRelease(CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)) == nil);
        CFPreferencesRemoveSuitePreferencesFromApp((__bridge CFStringRef)NSProcessInfo.processInfo.processName, suite);
        CHECK(CFBridgingRelease(CFPreferencesCopyAppValue(key, domain)) == nil);
        CHECK([foreign.domain isEqual:CFBridgingRelease(CFPreferencesCopyAppValue(key, suite))]);
    }
}

// --- [REFUSALS]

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
        NSWindow* const window = make_window();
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

TEST_CASE("Refused sheets cancel once on the main thread without attaching", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
        (void)NSApplication.sharedApplication;
        NSWindow* const parent = make_window();
        NSWindow* const ordinary = make_window();
        NSWindow* const critical = make_window();
        NSAlert* const alert = [NSAlert new];
        ordinary.title = @"ordinary window";
        critical.title = @"critical window";
        alert.messageText = @"alert text";

        TSTSheetDelegate* const ordinary_replies = [TSTSheetDelegate new];
        TSTSheetDelegate* const critical_replies = [TSTSheetDelegate new];
        TSTSheetDelegate* const alert_replies = [TSTSheetDelegate new];
        const auto complete = [](TSTSheetDelegate* replies) {
            return ^(NSModalResponse response) {
                [replies sheetDidEnd:nil returnCode:response contextInfo:nullptr];
            };
        };
        __block NSUInteger openings = 0;
        NSNotificationCenter* const notifications = NSNotificationCenter.defaultCenter;
        const auto observer = [notifications addObserverForName:NSWindowWillBeginSheetNotification
                                                         object:parent
                                                          queue:nil
                                                     usingBlock:^(NSNotification*) {
                                                         ++openings;
                                                     }];

        [parent beginSheet:ordinary completionHandler:complete(ordinary_replies)];
        [parent beginCriticalSheet:critical completionHandler:complete(critical_replies)];
        [alert beginSheetModalForWindow:parent completionHandler:complete(alert_replies)];
        CHECK([ordinary_replies replies].empty());
        CHECK([critical_replies replies].empty());
        CHECK([alert_replies replies].empty());
        CHECK(parent.sheets.count == 0U);

        const bool drained = drain_main_queue();
        [notifications removeObserver:observer];
        REQUIRE(drained);
        const std::vector cancelled{Sheet_reply{.sender = nil, .response = NSModalResponseAbort, .context = nullptr, .main_thread = true}};
        CHECK([ordinary_replies replies] == cancelled);
        CHECK([critical_replies replies] == cancelled);
        CHECK([alert_replies replies] == cancelled);
        CHECK(openings == 0U);
        CHECK_FALSE(ordinary.sheet);
        CHECK_FALSE(critical.sheet);
        CHECK(parent.sheets.count == 0U);
        const auto log = profile.log();
        REQUIRE(log != nil);
        const auto entries = [log componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
        REQUIRE(entries.count == 4U);
        CHECK([entries[0U] containsString:ordinary.title]);
        CHECK([entries[1U] containsString:critical.title]);
        CHECK([entries[2U] containsString:alert.messageText]);
    }
}

TEST_CASE("Refused delegate sheets return their sender and borrowed context once without attaching", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
        NSApplication* const app = NSApplication.sharedApplication;
        NSWindow* const parent = make_window();
        NSWindow* const sheet = make_window();
        NSAlert* const alert = [NSAlert new];
        sheet.title = @"delegate window";
        alert.messageText = @"delegate alert";
        TSTSheetDelegate* const sheet_delegate = [TSTSheetDelegate new];
        TSTSheetDelegate* const alert_delegate = [TSTSheetDelegate new];
        char sheet_context = 0;
        char alert_context = 0;
        const auto completion = @selector(sheetDidEnd:returnCode:contextInfo:);

        __block NSUInteger attachments = 0;
        NSNotificationCenter* const notifications = NSNotificationCenter.defaultCenter;
        const auto observer = [notifications addObserverForName:NSWindowWillBeginSheetNotification
                                                         object:parent
                                                          queue:nil
                                                     usingBlock:^(NSNotification*) {
                                                         ++attachments;
                                                     }];
        begin_legacy_sheet(app, sheet, parent, sheet_delegate, completion, sheet_context);
        begin_legacy_sheet(alert, parent, alert_delegate, completion, alert_context);
        CHECK([sheet_delegate replies].empty());
        CHECK([alert_delegate replies].empty());
        CHECK(parent.sheets.count == 0U);

        const auto drained = drain_main_queue();
        [notifications removeObserver:observer];
        REQUIRE(drained);
        const std::vector sheet_replies{Sheet_reply{.sender = sheet, .response = NSModalResponseAbort, .context = &sheet_context, .main_thread = true}};
        const std::vector alert_replies{Sheet_reply{.sender = alert, .response = NSModalResponseAbort, .context = &alert_context, .main_thread = true}};
        CHECK([sheet_delegate replies] == sheet_replies);
        CHECK([alert_delegate replies] == alert_replies);
        CHECK(attachments == 0U);
        CHECK(parent.sheets.count == 0U);
        CHECK_FALSE(sheet.sheet);
        CHECK(sheet.sheetParent == nil);
        const auto entries = [profile.log() componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
        REQUIRE(entries.count == 3U);
        CHECK([entries[0U] containsString:sheet.title]);
        CHECK([entries[1U] containsString:alert.messageText]);
    }
}

TEST_CASE("Sheets without a completion callback are refused and recorded", "[host]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
        NSApplication* const app = NSApplication.sharedApplication;
        NSWindow* const parent = make_window();
        NSWindow* const sheet = make_window();
        NSWindow* const critical = make_window();
        NSAlert* const alert = [NSAlert new];
        TSTSheetDelegate* const delegate = [TSTSheetDelegate new];
        sheet.title = @"sheet without a delegate";
        alert.messageText = @"alert without a selector";
        critical.title = @"critical sheet without a handler";

        begin_legacy_sheet(app, sheet, parent, nil, @selector(sheetDidEnd:returnCode:contextInfo:), std::nullopt);
        begin_legacy_sheet(alert, parent, delegate, nullptr, std::nullopt);
        [parent beginCriticalSheet:critical completionHandler:nil];
        REQUIRE(drain_main_queue());
        CHECK([delegate replies].empty());
        CHECK(parent.sheets.count == 0U);
        CHECK_FALSE(critical.sheet);
        const auto entries = [profile.log() componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
        REQUIRE(entries.count == 4U);
        CHECK([entries[0U] containsString:sheet.title]);
        CHECK([entries[1U] containsString:alert.messageText]);
        CHECK([entries[2U] containsString:critical.title]);
    }
}

TEST_CASE("Only the thread refreshing a license can suppress a modal refusal", "[host][concurrency]") {
    @autoreleasepool {
        const Profile profile;
        REQUIRE(background_install(profile.domain.UTF8String, profile.alerts.UTF8String));
        NSApplication* const app = NSApplication.sharedApplication;
        NSWindow* const window = make_window();
        window.title = profile.domain;
        background_license_progress_set(1);
        CHECK([app _orderFrontModalWindow:window relativeToWindow:nil] == app);
        background_license_progress_set(0);
        REQUIRE_FALSE([NSFileManager.defaultManager fileExistsAtPath:profile.alerts]);

        std::latch enabled{1};
        std::latch observed{1};
        const std::jthread worker{[&](std::stop_token stop) {
            const std::stop_callback release{stop, [&observed] noexcept { observed.count_down(); }};
            background_license_progress_set(1);
            enabled.count_down();
            observed.wait();
            background_license_progress_set(0);
        }};
        enabled.wait();
        CHECK([app _orderFrontModalWindow:window relativeToWindow:nil] == app);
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
