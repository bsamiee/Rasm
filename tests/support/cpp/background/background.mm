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
#import <Foundation/NSData.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSProcessInfo.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUserDefaults.h>
#include <boost/scope/scope_exit.hpp>
#include <boost/scope/unique_fd.hpp>
#include <fcntl.h>
#import <objc/runtime.h>
#include <os/lock.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cerrno>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <format>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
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

struct Config {
    NSString* domain;
    NSString* application;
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
    static auto publish_bundle() -> CFStringRef _Nullable;
    static auto apply(Config requested) -> bool;

    static inline constinit os_unfair_lock installation = OS_UNFAIR_LOCK_INIT;
    static inline constinit std::atomic<const Config* _Nullable> config{nullptr};
    static inline constinit std::atomic<CFStringRef _Nullable> rhino_bundle_id{nullptr};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [LOGGING]

template <typename State, std::invocable<const State&> Step>
auto exhaust(State state, Step step) noexcept -> void {
    for (std::optional<State> held{std::move(state)}; held.has_value(); held = std::invoke(step, *held)) {
    }
}

auto write_record(int file, std::string_view record) noexcept -> void {
    exhaust(std::span{record}, [file](std::span<const char> pending) {
        const auto written = pending.empty() ? 0 : ::write(file, pending.data(), pending.size());
        const bool advanced = written > 0 || (written < 0 && errno == EINTR);
        return advanced ? std::optional{pending.subspan(static_cast<std::size_t>(std::max(written, decltype(written){0})))} : std::nullopt;
    });
}

// --- [BOUNDARIES]

template <typename Fallback, std::invocable Operation>
auto contain(Fallback fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation&> try {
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
            write_record(STDERR_FILENO, "[background] Unable to record the refused window\n");
        }
    }
}

// --- [HOST]

auto rhino() -> NSBundle* { return MRDocumentWindow.class == Nil ? nil : NSBundle.rhinoApplicationBundle; }

// --- [PREFERENCES]

auto Background::rhino_bundle() -> CFStringRef _Nullable {
    const CFStringRef cached = rhino_bundle_id.load(std::memory_order_acquire);
    return cached != nullptr || MRDocumentWindow.class == Nil ? cached : publish_bundle();
}

auto Background::publish_bundle() -> CFStringRef _Nullable {
    @autoreleasepool {
        CFStringRef published = nullptr;
        auto retained = std::unique_ptr<std::remove_pointer_t<CFStringRef>, decltype([](CFStringRef value) noexcept { CFRelease(value); })>{(__bridge_retained CFStringRef)rhino().bundleIdentifier};
        return retained && rhino_bundle_id.compare_exchange_strong(published, retained.get(), std::memory_order_acq_rel, std::memory_order_acquire) ? retained.release() : published;
    }
}

template <auto Function, std::size_t Application>
constexpr Interposition<std::remove_pointer_t<decltype(Function)>> redirection{.replacement =
                                                                                   [](auto... arguments) {
                                                                                       auto values = std::tuple{arguments...};
                                                                                       CFStringRef& app = std::get<Application>(values);
                                                                                       const auto config = app != nullptr ? Background::configuration() : std::nullopt;
                                                                                       app = config
                                                                                                 .transform([app](const Config& cfg) -> CFStringRef {
                                                                                                     const CFStringRef bundle = Background::rhino_bundle();
                                                                                                     const bool is_host = app == kCFPreferencesCurrentApplication
                                                                                                                          || CFEqual(app, (__bridge CFStringRef)cfg.application) != 0U
                                                                                                                          || (bundle != nullptr && CFEqual(app, bundle) != 0U);
                                                                                                     return is_host ? (__bridge CFStringRef)cfg.domain : app;
                                                                                                 })
                                                                                                 .value_or(app);
                                                                                       return std::apply(Function, values);
                                                                                   },
    .original = Function};

// --- [REFUSALS]

auto write_stderr(std::string_view line) -> void { write_record(STDERR_FILENO, std::format("[background] {}\n", line)); }

auto append_alert(const Config& cfg, std::string_view line) -> void {
    const std::unique_ptr<std::remove_pointer_t<filesec_t>, decltype(&filesec_free)> permissions{filesec_init(), &filesec_free};
    const mode_t mode = 0644;
    const bool permitted = permissions && filesec_set_property(permissions.get(), FILESEC_MODE, &mode) == 0;
    const boost::scope::unique_fd file{permitted ? ::openx_np(cfg.alerts_path.c_str(), O_WRONLY | O_CREAT | O_APPEND, permissions.get()) : -1};
    auto record = std::string{line};
    std::ranges::replace(record, '\n', ' ');
    record += '\n';
    write_record(file.get(), record);
}

auto refuse(NSString* const line) -> void {
    NSData* const text = [line dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    const std::string_view record{static_cast<const char*>(text.bytes), text.length};
    write_stderr(record);
    std::ranges::for_each(Background::configuration(), [record](const Config& cfg) { append_alert(cfg, record); });
}

auto texts_of(NSView* const view) -> NSString* {
    NSMutableArray<NSString*>* const texts = [NSMutableArray arrayWithObject:[view isKindOfClass:NSTextField.class] ? static_cast<NSTextField*>(view).stringValue : @""];
    [view.subviews enumerateObjectsUsingBlock:^(NSView* child, NSUInteger, BOOL*) {
        [texts addObject:texts_of(child)];
    }];
    [texts removeObject:@""];
    return [texts componentsJoinedByString:@" | "];
}

auto refuse_window(NSString* const kind, NSWindow* const window) -> void {
    refuse([NSString stringWithFormat:@"%@ refused: %@ '%@' %@", kind, NSStringFromClass(window.class), window.title, texts_of(window.contentView)]);
}

// --- [HOOKS]

template <typename Prepare>
struct Hook {
    Method _Nullable method;
    Prepare prepare;
};

struct Discard {
    using pointer = IMP;

    static auto operator()(IMP implementation) noexcept -> void { imp_removeBlock(implementation); }
};

struct Replacement {
    Class owner;
    SEL selector;
    Method _Nonnull method;
    std::unique_ptr<void, Discard> implementation;

    auto install() -> void { class_replaceMethod(owner, selector, implementation.release(), method_getTypeEncoding(method)); }
};

template <typename Receiver, typename Result, typename... Arguments, typename Body>
auto hook(Class owner, SEL selector, Body body) {
    return Hook{.method = class_getInstanceMethod(owner, selector), .prepare = [owner, selector, body](Method _Nonnull method) {
                    const auto original = std::bit_cast<Result (*)(Receiver, SEL, Arguments...)>(method_getImplementation(method));
                    const auto replacement = imp_implementationWithBlock(^Result(Receiver receiver, Arguments... arguments) {
                        return std::invoke(body, receiver, [=](Arguments... passed) { return std::invoke(original, receiver, selector, passed...); }, arguments...);
                    });
                    return Replacement{.owner = owner, .selector = selector, .method = method, .implementation = std::unique_ptr<void, Discard>{replacement}};
                }};
}

auto document_window(NSWindow* window) -> std::optional<NSWindow*> { return [window isKindOfClass:MRDocumentWindow.class] ? std::optional{window} : std::nullopt; }

auto hide_document(NSWindow* window, std::invocable<NSWindowOrderingMode, NSInteger> auto order) -> void {
    std::ranges::for_each(document_window(window), [&order](NSWindow* document) {
        document.alphaValue = 0;
        document.ignoresMouseEvents = YES;
        std::invoke(order, NSWindowBelow, 0);
    });
}

auto document_class(NSString* type) -> Class {
    NSArray<NSDictionary<NSString*, NSString*>*>* const rows = rhino().infoDictionary[@"CFBundleDocumentTypes"];
    __block Class found = Nil;
    [rows enumerateObjectsUsingBlock:^(NSDictionary<NSString*, NSString*>* row, NSUInteger, BOOL* stop) {
        NSString* const declared = row[@"NSDocumentClass"];
        found = declared != nil && [row[@"CFBundleTypeName"] isEqualToString:type] ? NSClassFromString(declared) : Nil;
        *stop = found != Nil;
    }];
    return found;
}

auto text_of(std::string_view bytes) -> NSString* _Nullable { return bytes.empty() ? nil : [[NSString alloc] initWithBytes:bytes.data() length:bytes.size() encoding:NSUTF8StringEncoding]; }

auto requested_config(std::string_view preferences, std::string_view alerts, NSString* application) -> std::optional<Config> {
    NSString* const domain = text_of(preferences);
    NSUserDefaults* const suite = domain != nil ? [[NSUserDefaults alloc] initWithSuiteName:domain] : nil;
    return suite == nil || application == nil || text_of(alerts) == nil ? std::nullopt
                                                                        : std::optional{Config{.domain = domain, .application = application, .suite = suite, .alerts_path = std::string{alerts}}};
}

auto Background::install(std::string_view preferences, std::string_view alerts, NSString* application) -> bool {
    return requested_config(preferences, alerts, application)
        .transform([](Config requested) {
            os_unfair_lock_lock(&installation);
            const boost::scope::scope_exit unlock{[] noexcept { os_unfair_lock_unlock(&installation); }};
            const auto active = configuration();
            return active ? [active->domain isEqualToString:requested.domain] && active->alerts_path == requested.alerts_path : apply(std::move(requested));
        })
        .value_or(false);
}

auto Background::apply(Config requested) -> bool {
    const auto order_selector = @selector(orderWindow:relativeTo:);
    const auto order_method = class_getInstanceMethod(NSWindow.class, order_selector);
    const auto order =
        order_method == nullptr ? nullptr : std::bit_cast<void (*)(NSWindow*, SEL, NSWindowOrderingMode, NSInteger)>(method_getImplementation(static_cast<Method _Nonnull>(order_method)));
    const auto hide = [=](NSWindow* window) { hide_document(window, [=](NSWindowOrderingMode place, NSInteger relative) { order(window, order_selector, place, relative); }); };
    const auto hooks = std::make_tuple(hook<id, NSUserDefaults*>(object_getClass(NSUserDefaults.class),
                                           @selector(standardUserDefaults),
                                           [](id, auto original) {
                                               const auto cfg = Background::configuration();
                                               return cfg ? cfg->suite : original();
                                           }),
        hook<NSWindow*, void, NSWindowOrderingMode, NSInteger>(NSWindow.class,
            order_selector,
            [hide](NSWindow* window, auto original, NSWindowOrderingMode place, NSInteger relative) { place == NSWindowOut ? original(place, relative) : hide(window); }),
        hook<NSWindow*, void>(NSWindow.class, @selector(orderFrontRegardless), [hide](NSWindow* window, auto) { hide(window); }),
        hook<NSWindow*, void, id>(NSWindow.class, @selector(makeKeyAndOrderFront:), [hide](NSWindow* window, auto, id) { hide(window); }),
        hook<NSWindow*, void, BOOL>(NSWindow.class, @selector(setIsVisible:), [hide](NSWindow* window, auto original, BOOL visible) { visible ? hide(window) : original(visible); }),
        hook<NSApplication*, BOOL, NSApplicationActivationPolicy>(
            NSApplication.class, @selector(setActivationPolicy:), [](NSApplication*, auto original, NSApplicationActivationPolicy) { return original(NSApplicationActivationPolicyProhibited); }),
        hook<NSApplication*, void, BOOL>(NSApplication.class, @selector(activateIgnoringOtherApps:), [](NSApplication*, auto, BOOL) {}),
        hook<NSApplication*, void>(NSApplication.class, @selector(activate), [](NSApplication*, auto) {}),
        hook<NSApplication*, void, id>(NSApplication.class, @selector(unhide:), [](NSApplication*, auto, id) {}),
        hook<NSApplication*, void>(NSApplication.class, @selector(unhideWithoutActivation), [](NSApplication*, auto) {}),
        hook<NSApplication*, NSModalResponse, NSWindow*>(NSApplication.class,
            @selector(runModalForWindow:),
            [](NSApplication*, auto, NSWindow* window) {
                contain([window] { refuse_window(@"modal window", window); });
                return NSModalResponseAbort;
            }),
        hook<NSApplication*, NSModalResponse, NSModalSession>(NSApplication.class,
            @selector(runModalSession:),
            [](NSApplication*, auto original, NSModalSession session) { return Background::license_progress ? original(session) : NSModalResponseAbort; }),
        hook<NSRunningApplication*, BOOL, NSApplicationActivationOptions>(
            NSRunningApplication.class, @selector(activateWithOptions:), [](NSRunningApplication*, auto, NSApplicationActivationOptions) { return NO; }),
        hook<NSAlert*, NSModalResponse>(NSAlert.class,
            @selector(runModal),
            [](NSAlert* alert, auto) {
                contain([alert] { refuse([NSString stringWithFormat:@"alert refused: %@ | %@", alert.messageText, alert.informativeText]); });
                return NSModalResponseAbort;
            }),
        hook<NSDocumentController*, Class, NSString*>(NSDocumentController.class,
            @selector(documentClassForType:),
            [](NSDocumentController*, auto original, NSString* type) {
                const Class named = document_class(type);
                return named != Nil ? named : original(type);
            }),
        hook<NSApplication*, void, NSWindow*, NSWindow*>(NSApplication.class, @selector(_orderFrontModalWindow:relativeToWindow:), [](NSApplication*, auto, NSWindow* window, NSWindow*) {
            const auto answer = Background::license_progress ? +[](NSWindow*) {} : +[](NSWindow* refused) { refuse_window(@"modal session", refused); };
            contain([answer, window] { answer(window); });
        }));
    return std::apply([](const auto&... held) { return ((held.method != nullptr) && ...); }, hooks) && [&] {
        auto cfg = std::make_unique<Config>(std::move(requested));
        auto replacements = std::apply([](const auto&... held) { return std::array{held.prepare(static_cast<Method _Nonnull>(held.method))...}; }, hooks);
        return std::ranges::all_of(replacements, [](const Replacement& held) { return held.implementation != nullptr; }) && [&] {
            std::ranges::for_each(replacements, &Replacement::install);
            config.store(cfg.release(), std::memory_order_release);
            return true;
        }();
    }();
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
            return state == kProcessTransformToBackgroundApplication ? TransformProcessType(process, state) : contain<OSStatus>(noErr, [state] {
                write_stderr(std::format("refused TransformProcessType({})", static_cast<unsigned int>(state)));
                return static_cast<OSStatus>(noErr);
            });
        },
        .original = TransformProcessType};
} interposed{};

extern "C" bool rasm_background_install(const char* const preferences, const char* const alerts) noexcept {
    @autoreleasepool {
        NSString* const application = NSProcessInfo.processInfo.processName;
        return contain(false, [preferences, alerts, application] {
            return preferences != nullptr && alerts != nullptr && Background::install(static_cast<const char* _Nonnull>(preferences), static_cast<const char* _Nonnull>(alerts), application);
        });
    }
}

extern "C" void rasm_background_license_progress_set(const std::int32_t active) noexcept { Background::license_progress = active != 0; }
