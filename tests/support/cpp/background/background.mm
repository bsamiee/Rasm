#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "background.h"

#import <AppKit/NSAlert.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSDocumentController.h>
#import <AppKit/NSRunningApplication.h>
#import <AppKit/NSTextField.h>
#import <AppKit/NSView.h>
#import <AppKit/NSWindow.h>
#import <AppKit/NSWindowScripting.h>
#include <CoreFoundation/CFPreferences.h>
#include <CoreFoundation/CFString.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSBundle.h>
#import <Foundation/NSData.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSFileHandle.h>
#import <Foundation/NSProcessInfo.h>
#import <Foundation/NSStream.h>
#import <Foundation/NSString.h>
#import <Foundation/NSThread.h>
#import <Foundation/NSUserDefaults.h>
#import <objc/runtime.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>

#import "background_spi.h"

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_runtime_visible))
@interface MRDocumentWindow : NSWindow
@end

@interface NSBundle (MRAdditions)
+ (NSBundle*)rhinoApplicationBundle;
@end

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr char domain_key{};
constexpr char application_key{};
constexpr char suite_key{};
constexpr char alerts_key{};
constexpr char license_progress_key{};

}

// --- [MODELS] --------------------------------------------------------------------------

namespace {

template <typename Function>
struct Interposition {
    Function* replacement;
    Function* original;
};

struct Exchange {
    Class owner;
    SEL original;
    SEL replacement;
};

struct Resolved_exchange {
    Method original;
    Method replacement;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [HOST]

auto rhino() -> NSBundle* { return MRDocumentWindow.class == Nil ? nil : NSBundle.rhinoApplicationBundle; }

// --- [PREFERENCES]

template <auto Function, std::size_t Application>
constexpr Interposition<std::remove_pointer_t<decltype(Function)>> redirection{
    .replacement =
        [](auto... arguments) {
            NSString* const domain = objc_getAssociatedObject(NSUserDefaults.class, &domain_key);
            NSString* const application = objc_getAssociatedObject(NSUserDefaults.class, &application_key);
            auto values = std::tuple{arguments...};
            CFStringRef& app = std::get<Application>(values);
            const auto named = (__bridge NSString*)app;
            if (domain != nil && (app == kCFPreferencesCurrentApplication || [application isEqualToString:named] || [rhino().bundleIdentifier isEqualToString:named])) {
                app = (__bridge CFStringRef)domain;
            }
            return std::apply(Function, values);
        },
    .original = Function,
};

// --- [REFUSALS]

auto report(NSString* const line) -> void {
    NSData* const record = [[NSString stringWithFormat:@"[background] %@\n", line] dataUsingEncoding:NSUTF8StringEncoding];
    if (record != nil) {
        [NSFileHandle.fileHandleWithStandardError writeData:record error:nil];
    }
}

auto refuse(NSString* const line) -> void {
    report(line);
    NSString* const alerts = objc_getAssociatedObject(NSApplication.class, &alerts_key);
    NSData* const record = [[[line stringByReplacingOccurrencesOfString:@"\n" withString:@" "] stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    if (alerts == nil || record == nil) {
        return;
    }
    NSOutputStream* const log = [NSOutputStream outputStreamToFileAtPath:alerts append:YES];
    [log open];
    [log write:static_cast<const std::uint8_t*>(record.bytes) maxLength:record.length];
    [log close];
}

auto texts_of(NSView* const view) -> NSString* {
    NSMutableArray<NSString*>* const texts = [NSMutableArray arrayWithObject:[view isKindOfClass:NSTextField.class] ? static_cast<NSTextField*>(view).stringValue : @""];
    for (NSView* const child in view.subviews) {
        [texts addObject:texts_of(child)];
    }
    [texts removeObject:@""];
    return [texts componentsJoinedByString:@" | "];
}

auto refuse_window(NSString* const kind, NSWindow* const window) -> void {
    refuse([NSString stringWithFormat:@"%@ refused: %@ '%@' %@", kind, NSStringFromClass(window.class), window.title, texts_of(window.contentView)]);
}

auto licensing() -> bool { return objc_getAssociatedObject(NSThread.currentThread, &license_progress_key) != nil; }

}

// --- [COMPOSITION] ---------------------------------------------------------------------

@implementation NSUserDefaults (RASMBackground)

+ (NSUserDefaults*)rasm_standardUserDefaults {
    NSUserDefaults* const suite = objc_getAssociatedObject(NSUserDefaults.class, &suite_key);
    return suite == nil ? [self rasm_standardUserDefaults] : suite;
}

@end

@implementation NSWindow (RASMBackground)

- (void)rasm_orderHidden {
    if ([self isKindOfClass:MRDocumentWindow.class]) {
        self.alphaValue = 0;
        self.ignoresMouseEvents = YES;
        [self rasm_orderWindow:NSWindowBelow relativeTo:0];
    }
}

- (void)rasm_orderWindow:(NSWindowOrderingMode)place relativeTo:(NSInteger)relative_to {
    if (place == NSWindowOut) {
        [self rasm_orderWindow:place relativeTo:relative_to];
    } else {
        [self rasm_orderHidden];
    }
}

- (void)rasm_orderFrontRegardless {
    [self rasm_orderHidden];
}

- (void)rasm_makeKeyAndOrderFront:(id)sender {
    [self rasm_orderHidden];
}

- (void)rasm_setIsVisible:(BOOL)visible {
    if (visible) {
        [self rasm_orderHidden];
    } else {
        [self rasm_setIsVisible:visible];
    }
}

@end

@implementation NSApplication (RASMBackground)

- (BOOL)rasm_setActivationPolicy:(NSApplicationActivationPolicy)policy {
    return [self rasm_setActivationPolicy:NSApplicationActivationPolicyProhibited];
}

- (void)rasm_activateIgnoringOtherApps:(BOOL)ignoring {
}

- (void)rasm_activate {
}

- (void)rasm_unhide:(id)sender {
}

- (void)rasm_unhideWithoutActivation {
}

- (NSModalResponse)rasm_runModalForWindow:(NSWindow*)window {
    refuse_window(@"modal window", window);
    return NSModalResponseAbort;
}

- (void)rasm_orderFrontModalWindow:(NSWindow*)window relativeToWindow:(NSWindow*)relative {
    if (!licensing()) {
        refuse_window(@"modal session", window);
    }
}

- (NSModalResponse)rasm_runModalSession:(NSModalSession)session {
    return licensing() ? [self rasm_runModalSession:session] : NSModalResponseAbort;
}

@end

@implementation NSRunningApplication (RASMBackground)

- (BOOL)rasm_activateWithOptions:(NSApplicationActivationOptions)options {
    return NO;
}

@end

@implementation NSAlert (RASMBackground)

- (NSModalResponse)rasm_runModal {
    refuse([NSString stringWithFormat:@"alert refused: %@ | %@", self.messageText, self.informativeText]);
    return NSModalResponseAbort;
}

@end

@implementation NSDocumentController (RASMBackground)

- (nullable Class)rasm_documentClassForType:(NSString*)type {
    for (NSDictionary<NSString*, NSString*>* const row in rhino().infoDictionary[@"CFBundleDocumentTypes"]) {
        NSString* const declared = row[@"NSDocumentClass"];
        const Class named = declared != nil && [row[@"CFBundleTypeName"] isEqualToString:type] ? NSClassFromString(declared) : Nil;
        if (named != Nil) {
            return named;
        }
    }
    return [self rasm_documentClassForType:type];
}

@end

namespace {

auto resolve_modal_exchange() -> std::optional<Resolved_exchange> {
    unsigned int count = 0U;
    const std::unique_ptr<Method, decltype(&std::free)> methods{class_copyMethodList(NSApplication.class, &count), &std::free};
#pragma clang unsafe_buffer_usage begin
    const std::span<Method> list{methods.get(), count};
#pragma clang unsafe_buffer_usage end
    const auto found = std::ranges::find_if(list, [](Method method) { return std::string_view{sel_getName(method_getName(method))} == "_orderFrontModalWindow:relativeToWindow:"; });
    auto* const replacement = class_getInstanceMethod(NSApplication.class, @selector(rasm_orderFrontModalWindow:relativeToWindow:));
    if (found == list.end() || replacement == nullptr) {
        return std::nullopt;
    }
    return Resolved_exchange{.original = *found, .replacement = replacement};
}

auto install(std::string_view preferences, std::string_view alerts, NSString* application) -> bool {
    if (preferences.empty() || alerts.empty()) {
        return false;
    }
    NSString* const domain = [[NSString alloc] initWithBytes:preferences.data() length:preferences.size() encoding:NSUTF8StringEncoding];
    NSString* const alert_path = [[NSString alloc] initWithBytes:alerts.data() length:alerts.size() encoding:NSUTF8StringEncoding];
    if (domain == nil || alert_path == nil || application == nil) {
        return false;
    }
    static std::atomic<bool> active{false};
    const auto matches_active = [domain, alert_path] {
        NSString* const configured_domain = objc_getAssociatedObject(NSUserDefaults.class, &domain_key);
        NSString* const configured_alerts = objc_getAssociatedObject(NSApplication.class, &alerts_key);
        return [configured_domain isEqualToString:domain] && [configured_alerts isEqualToString:alert_path];
    };
    if (active.load(std::memory_order_acquire)) {
        return matches_active();
    }
    NSUserDefaults* const suite = [[NSUserDefaults alloc] initWithSuiteName:domain];
    if (suite == nil) {
        return false;
    }

    const std::array exchanges{
        Exchange{.owner = object_getClass(NSUserDefaults.class), .original = @selector(standardUserDefaults), .replacement = @selector(rasm_standardUserDefaults)},
        Exchange{.owner = NSWindow.class, .original = @selector(orderWindow:relativeTo:), .replacement = @selector(rasm_orderWindow:relativeTo:)},
        Exchange{.owner = NSWindow.class, .original = @selector(orderFrontRegardless), .replacement = @selector(rasm_orderFrontRegardless)},
        Exchange{.owner = NSWindow.class, .original = @selector(makeKeyAndOrderFront:), .replacement = @selector(rasm_makeKeyAndOrderFront:)},
        Exchange{.owner = NSWindow.class, .original = @selector(setIsVisible:), .replacement = @selector(rasm_setIsVisible:)},
        Exchange{.owner = NSApplication.class, .original = @selector(setActivationPolicy:), .replacement = @selector(rasm_setActivationPolicy:)},
        Exchange{.owner = NSApplication.class, .original = @selector(activateIgnoringOtherApps:), .replacement = @selector(rasm_activateIgnoringOtherApps:)},
        Exchange{.owner = NSApplication.class, .original = @selector(activate), .replacement = @selector(rasm_activate)},
        Exchange{.owner = NSApplication.class, .original = @selector(unhide:), .replacement = @selector(rasm_unhide:)},
        Exchange{.owner = NSApplication.class, .original = @selector(unhideWithoutActivation), .replacement = @selector(rasm_unhideWithoutActivation)},
        Exchange{.owner = NSApplication.class, .original = @selector(runModalForWindow:), .replacement = @selector(rasm_runModalForWindow:)},
        Exchange{.owner = NSApplication.class, .original = @selector(runModalSession:), .replacement = @selector(rasm_runModalSession:)},
        Exchange{.owner = NSRunningApplication.class, .original = @selector(activateWithOptions:), .replacement = @selector(rasm_activateWithOptions:)},
        Exchange{.owner = NSAlert.class, .original = @selector(runModal), .replacement = @selector(rasm_runModal)},
        Exchange{.owner = NSDocumentController.class, .original = @selector(documentClassForType:), .replacement = @selector(rasm_documentClassForType:)},
    };
    std::array<Resolved_exchange, exchanges.size() + 1U> resolved{};
    for (std::size_t index = 0U; index < exchanges.size(); ++index) {
        auto* const original = class_getInstanceMethod(exchanges[index].owner, exchanges[index].original);
        auto* const replacement = class_getInstanceMethod(exchanges[index].owner, exchanges[index].replacement);
        if (original == nullptr || replacement == nullptr) {
            return false;
        }
        resolved[index] = {.original = original, .replacement = replacement};
    }
    const std::optional<Resolved_exchange> modal = resolve_modal_exchange();
    if (!modal) {
        return false;
    }
    resolved[exchanges.size()] = *modal;

    static std::once_flag installed;
    std::call_once(installed, [&] {
        objc_setAssociatedObject(NSUserDefaults.class, &domain_key, domain, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(NSUserDefaults.class, &application_key, application, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(NSUserDefaults.class, &suite_key, suite, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(NSApplication.class, &alerts_key, alert_path, OBJC_ASSOCIATION_RETAIN);
        for (const Resolved_exchange& entry : resolved) {
            method_exchangeImplementations(entry.original, entry.replacement);
        }
        active.store(true, std::memory_order_release);
    });
    return matches_active();
}

}

[[gnu::used, gnu::section("__DATA,__interpose")]] constexpr struct {
    Interposition<decltype(CFPreferencesCopyAppValue)> copy_app_value{redirection<CFPreferencesCopyAppValue, 1>};
    Interposition<decltype(CFPreferencesSetAppValue)> set_app_value{redirection<CFPreferencesSetAppValue, 2>};
    Interposition<decltype(CFPreferencesAppSynchronize)> app_synchronize{redirection<CFPreferencesAppSynchronize, 0>};
    Interposition<decltype(CFPreferencesGetAppBooleanValue)> get_app_boolean_value{redirection<CFPreferencesGetAppBooleanValue, 1>};
    Interposition<decltype(CFPreferencesGetAppIntegerValue)> get_app_integer_value{redirection<CFPreferencesGetAppIntegerValue, 1>};
    Interposition<decltype(CFPreferencesCopyValue)> copy_value{redirection<CFPreferencesCopyValue, 1>};
    Interposition<decltype(CFPreferencesSetValue)> set_value{redirection<CFPreferencesSetValue, 2>};
    Interposition<decltype(CFPreferencesSynchronize)> synchronize{redirection<CFPreferencesSynchronize, 0>};
    Interposition<decltype(CFPreferencesCopyKeyList)> copy_key_list{redirection<CFPreferencesCopyKeyList, 0>};
    Interposition<decltype(TransformProcessType)> transform_process_type{
        .replacement = [](const ProcessSerialNumber* const process, const ProcessApplicationTransformState state) -> OSStatus {
            if (state == kProcessTransformToBackgroundApplication) {
                return TransformProcessType(process, state);
            }
            report([NSString stringWithFormat:@"refused TransformProcessType(%u)", state]);
            return noErr;
        },
        .original = TransformProcessType,
    };
} interposed{};

namespace {

template <std::invocable Operation>
auto contain(Operation&& operation) noexcept -> void {
    @autoreleasepool {
        try {
            std::invoke(std::forward<Operation>(operation));
        } catch (...) {
            return;
        }
    }
}

template <typename Fallback, std::invocable Operation>
auto contain(Fallback&& fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation&> {
    @autoreleasepool {
        try {
            return std::invoke(std::forward<Operation>(operation));
        } catch (...) {
            return std::forward<Fallback>(fallback);
        }
    }
}

}

extern "C" bool rasm_background_install(const char* const preferences, const char* const alerts) noexcept {
    @autoreleasepool {
        NSString* const application = NSProcessInfo.processInfo.processName;
        return contain(false, [preferences, alerts, application] {
            return preferences != nullptr && alerts != nullptr && install(static_cast<const char* _Nonnull>(preferences), static_cast<const char* _Nonnull>(alerts), application);
        });
    }
}

extern "C" void rasm_background_license_progress_set(const std::int32_t active) noexcept {
    contain([active] { objc_setAssociatedObject(NSThread.currentThread, &license_progress_key, active == 0 ? nil : @YES, OBJC_ASSOCIATION_RETAIN); });
}
