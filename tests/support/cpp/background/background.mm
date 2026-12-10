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
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFPreferences.h>
#include <CoreFoundation/CFString.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSBundle.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSProcessInfo.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUserDefaults.h>
#include <boost/scope/scope_exit.hpp>
#include <fcntl.h>
#import <objc/runtime.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <format>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <string>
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

struct Config {
    CFStringRef domain;
    CFStringRef application;
    NSUserDefaults* suite;
    std::string alerts_path;
};

class Background {
public:
    static auto install(std::string_view preferences, std::string_view alerts, NSString* application) -> bool;

    static auto configuration() noexcept -> std::optional<const Config&> {
        const Config* const current = config.load(std::memory_order_acquire);
        return current != nullptr ? std::optional<const Config&>{*current} : std::nullopt;
    }

    static auto rhino_bundle() -> CFStringRef _Nullable;

    static inline constinit thread_local bool license_progress{false};

private:
    static inline constinit std::once_flag installed{};
    static inline constinit std::atomic<const Config* _Nullable> config{nullptr};
    static inline constinit std::atomic<CFStringRef _Nullable> rhino_bundle_id{nullptr};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [BOUNDARIES]

template <typename Fallback, std::invocable Operation>
auto contain_in_pool(Fallback fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation&> try {
    return std::invoke(std::forward<Operation>(operation));
} catch (...) {
    return fallback;
}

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

// --- [HOST]

auto rhino() -> NSBundle* { return MRDocumentWindow.class == Nil ? nil : NSBundle.rhinoApplicationBundle; }

// --- [PREFERENCES]

auto Background::rhino_bundle() -> CFStringRef _Nullable {
    CFStringRef cached = rhino_bundle_id.load(std::memory_order_acquire);
    if (cached != nullptr || MRDocumentWindow.class == Nil) {
        return cached;
    }
    @autoreleasepool {
        const auto bundle = rhino().bundleIdentifier;
        auto retained = std::unique_ptr<std::remove_pointer_t<CFStringRef>, decltype([](CFStringRef value) noexcept { CFRelease(value); })>{(__bridge_retained CFStringRef)bundle};
        return retained && rhino_bundle_id.compare_exchange_strong(cached, retained.get(), std::memory_order_acq_rel, std::memory_order_acquire) ? retained.release() : cached;
    }
}

template <auto Function, std::size_t Application>
constexpr Interposition<std::remove_pointer_t<decltype(Function)>> redirection{
    .replacement =
        [](auto... arguments) {
            auto values = std::tuple{arguments...};
            CFStringRef& app = std::get<Application>(values);
            if (const auto cfg = Background::configuration(); cfg && app != nullptr) {
                const CFStringRef bundle = Background::rhino_bundle();
                if (app == kCFPreferencesCurrentApplication || CFEqual(app, cfg->application) != 0U || (bundle != nullptr && CFEqual(app, bundle) != 0U)) {
                    app = cfg->domain;
                }
            }
            return std::apply(Function, values);
        },
    .original = Function,
};

// --- [REFUSALS]

auto write_record(int file, std::string_view record) noexcept -> void {
    while (::write(file, record.data(), record.size()) < 0 && errno == EINTR) {
    }
}

auto write_stderr(std::string_view line) -> void { write_record(STDERR_FILENO, std::format("[background] {}\n", line)); }

auto append_alert(const Config& cfg, std::string_view line) -> void {
    const std::unique_ptr<std::remove_pointer_t<filesec_t>, decltype(&filesec_free)> permissions{filesec_init(), &filesec_free};
    const mode_t mode = 0644;
    if (!permissions || filesec_set_property(permissions.get(), FILESEC_MODE, &mode) != 0) {
        return;
    }
    const int file = ::openx_np(cfg.alerts_path.c_str(), O_WRONLY | O_CREAT | O_APPEND, permissions.get());
    if (file >= 0) {
        const boost::scope::scope_exit closed{[file] noexcept { const auto _ = ::close(file); }};
        auto record = std::string{line};
        std::ranges::replace(record, '\n', ' ');
        record += '\n';
        write_record(file, record);
    }
}

auto refuse(NSString* const line) -> void {
    if (const char* const text = line.UTF8String; text != nullptr) {
        const std::string_view record{text, [line lengthOfBytesUsingEncoding:NSUTF8StringEncoding]};
        write_stderr(record);
        if (const auto cfg = Background::configuration(); cfg) {
            append_alert(*cfg, record);
        }
    }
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

}

// --- [COMPOSITION] ---------------------------------------------------------------------

@implementation NSUserDefaults (RASMBackground)

+ (NSUserDefaults*)rasm_standardUserDefaults {
    const auto cfg = Background::configuration();
    return cfg ? cfg->suite : [self rasm_standardUserDefaults];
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
    contain([window] { refuse_window(@"modal window", window); });
    return NSModalResponseAbort;
}

- (void)rasm_orderFrontModalWindow:(NSWindow*)window relativeToWindow:(NSWindow*)relative {
    if (!Background::license_progress) {
        contain([window] { refuse_window(@"modal session", window); });
    }
}

- (NSModalResponse)rasm_runModalSession:(NSModalSession)session {
    return Background::license_progress ? [self rasm_runModalSession:session] : NSModalResponseAbort;
}

@end

@implementation NSRunningApplication (RASMBackground)

- (BOOL)rasm_activateWithOptions:(NSApplicationActivationOptions)options {
    return NO;
}

@end

@implementation NSAlert (RASMBackground)

- (NSModalResponse)rasm_runModal {
    contain([self] { refuse([NSString stringWithFormat:@"alert refused: %@ | %@", self.messageText, self.informativeText]); });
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

auto Background::install(std::string_view preferences, std::string_view alerts, NSString* application) -> bool {
    if (preferences.empty() || alerts.empty()) {
        return false;
    }
    NSString* const domain = [[NSString alloc] initWithBytes:preferences.data() length:preferences.size() encoding:NSUTF8StringEncoding];
    NSString* const alert_path = [[NSString alloc] initWithBytes:alerts.data() length:alerts.size() encoding:NSUTF8StringEncoding];
    if (domain == nil || alert_path == nil || application == nil) {
        return false;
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
        Exchange{.owner = NSApplication.class, .original = @selector(_orderFrontModalWindow:relativeToWindow:), .replacement = @selector(rasm_orderFrontModalWindow:relativeToWindow:)},
    };
    std::array<Resolved_exchange, exchanges.size()> resolved{};
    for (auto [entry, result] : std::views::zip(exchanges, resolved)) {
        result = Resolved_exchange{.original = class_getInstanceMethod(entry.owner, entry.original), .replacement = class_getInstanceMethod(entry.owner, entry.replacement)};
    }
    if (!std::ranges::all_of(resolved, [](const Resolved_exchange& entry) { return entry.original != nullptr && entry.replacement != nullptr; })) {
        return false;
    }

    std::call_once(installed, [&] {
        auto cfg = std::make_unique<Config>(Config{.domain = nullptr, .application = nullptr, .suite = suite, .alerts_path = std::string{alerts}});
        cfg->domain = (__bridge_retained CFStringRef)domain;
        cfg->application = (__bridge_retained CFStringRef)application;
        config.store(cfg.release(), std::memory_order_release);
        for (const Resolved_exchange& entry : resolved) {
            method_exchangeImplementations(entry.original, entry.replacement);
        }
    });
    const Config& cfg = *config.load(std::memory_order_acquire);
    return CFEqual(cfg.domain, (__bridge CFStringRef)domain) != 0U && cfg.alerts_path == alerts;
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
            return contain_in_pool<OSStatus>(noErr, [state] {
                write_stderr(std::format("refused TransformProcessType({})", static_cast<unsigned int>(state)));
                return static_cast<OSStatus>(noErr);
            });
        },
        .original = TransformProcessType,
    };
} interposed{};

extern "C" bool rasm_background_install(const char* const preferences, const char* const alerts) noexcept {
    @autoreleasepool {
        NSString* const application = NSProcessInfo.processInfo.processName;
        return contain_in_pool(false, [preferences, alerts, application] {
            return preferences != nullptr && alerts != nullptr && Background::install(static_cast<const char* _Nonnull>(preferences), static_cast<const char* _Nonnull>(alerts), application);
        });
    }
}

extern "C" void rasm_background_license_progress_set(const std::int32_t active) noexcept { Background::license_progress = active != 0; }
