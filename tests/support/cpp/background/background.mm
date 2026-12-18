#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "background.h"

#import <AppKit/NSAlert.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSDocument.h>
#import <AppKit/NSDocumentController.h>
#import <AppKit/NSRunningApplication.h>
#import <AppKit/NSTextField.h>
#import <AppKit/NSView.h>
#import <AppKit/NSWindow.h>
#import <AppKit/NSWindowScripting.h>
#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFPreferences.h>
#include <CoreFoundation/CFString.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSBundle.h>
#import <Foundation/NSCharacterSet.h>
#import <Foundation/NSData.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSProcessInfo.h>
#import <Foundation/NSString.h>
#import <Foundation/NSThread.h>
#import <Foundation/NSUserDefaults.h>
#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <os/lock.h>
#include <os/log.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cerrno>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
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
    NSString* process;
    NSString* _Nullable bundle;
    NSUserDefaults* suite;
    NSString* alerts;
};

struct HostBundle {
    NSString* _Nullable identifier;
    NSDictionary<NSString*, id>* _Nullable info;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Background {
public:
    static auto install(std::string_view preferences, std::string_view alerts) -> bool;

    static auto configuration() noexcept -> std::optional<const Config&> {
        const Config* const current = config.load(std::memory_order_acquire);
        return current != nullptr ? std::optional<const Config&>{*current} : std::nullopt;
    }

    static auto host_bundle() noexcept -> const HostBundle* _Nullable;

    static inline constinit thread_local bool license_progress{false};

private:
    static auto publish_bundle() -> const HostBundle* _Nullable;
    static auto apply(NSString* domain, NSString* alerts) -> bool;

    static inline constinit os_unfair_lock installation = OS_UNFAIR_LOCK_INIT;
    static inline constinit os_unfair_lock bundle_resolution = OS_UNFAIR_LOCK_INIT;
    static inline constinit std::atomic<const Config* _Nullable> config{nullptr};
    static inline constinit std::atomic<const HostBundle* _Nullable> bundle{nullptr};
    static inline constinit thread_local bool resolving_bundle{false};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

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
            os_log_error(OS_LOG_DEFAULT, "Unable to record the refused window");
        }
    }
}

// --- [PREFERENCES]

auto Background::host_bundle() noexcept -> const HostBundle* _Nullable {
    const auto* const cached = bundle.load(std::memory_order_acquire);
    return cached != nullptr || resolving_bundle ? cached : contain(nullptr, publish_bundle);
}

auto Background::publish_bundle() -> const HostBundle* _Nullable {
    @autoreleasepool {
        resolving_bundle = true;
        const boost::scope::scope_exit resolved{[] noexcept { resolving_bundle = false; }};
        os_unfair_lock_lock(&bundle_resolution);
        const boost::scope::scope_exit unlock{[] noexcept { os_unfair_lock_unlock(&bundle_resolution); }};
        const auto* const cached = bundle.load(std::memory_order_relaxed);
        const auto publish = [](NSBundle* application) static -> const HostBundle* {
            const auto* const published = std::make_unique<HostBundle>(HostBundle{.identifier = application.bundleIdentifier, .info = application.infoDictionary}).release();
            bundle.store(published, std::memory_order_release);
            return published;
        };
        NSBundle* const application = cached == nullptr && [NSBundle respondsToSelector:@selector(rhinoApplicationBundle)] ? NSBundle.rhinoApplicationBundle : nil;
        return application != nil ? publish(application) : cached;
    }
}

auto redirected(const Config& cfg, CFStringRef _Nullable app) noexcept -> CFStringRef _Nullable {
    const auto domain = (__bridge CFStringRef)cfg.domain;
    const auto matches = [app](CFStringRef _Nullable name) { return name != nullptr && CFEqual(app, name) != 0U; };
    const auto matches_rhino = [&] {
        const auto* const host = Background::host_bundle();
        return host != nullptr && matches((__bridge CFStringRef)host->identifier);
    };
    const bool local = app == nullptr || app == kCFPreferencesAnyApplication || matches(domain);
    const bool host = !local && (app == kCFPreferencesCurrentApplication || matches((__bridge CFStringRef)cfg.process) || matches((__bridge CFStringRef)cfg.bundle) || matches_rhino());
    return host ? domain : app;
}

auto redirected(const Config& cfg, NSString* app) noexcept -> NSString* { return (__bridge NSString*)redirected(cfg, (__bridge CFStringRef)app); }

template <auto Function, std::size_t... Domains>
constexpr Interposition<std::remove_pointer_t<decltype(Function)>> redirection{
    .replacement =
        [](auto... arguments) {
            const auto cfg = Background::configuration();
            const auto supplied = std::tuple{arguments...};
            const auto argument = [&]<std::size_t Index>(std::integral_constant<std::size_t, Index>) {
                const auto value = std::get<Index>(supplied);
                if constexpr (((Index == Domains) || ...)) {
                    return cfg ? redirected(*cfg, value) : value;
                } else {
                    return value;
                }
            };
            return [&]<std::size_t... Indices>(std::index_sequence<Indices...>) { return Function(argument(std::integral_constant<std::size_t, Indices>{})...); }(
                std::index_sequence_for<decltype(arguments)...>{});
        },
    .original = Function
};

// --- [REFUSALS]

auto appended(NSString* const path, NSData* const record) -> bool {
    static constinit os_unfair_lock logging = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&logging);
    const boost::scope::scope_exit unlock{[] noexcept { os_unfair_lock_unlock(&logging); }};
    const int descriptor = open(path.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR);
    const auto write_all = [&] {
        const boost::scope::scope_exit close_file{[descriptor] noexcept { static_cast<void>(close(descriptor)); }};
        const auto append = [descriptor](std::string_view remaining) -> std::optional<std::string_view> {
            const ssize_t written = write(descriptor, remaining.data(), remaining.size());
            return written > 0 ? std::optional{remaining.substr(static_cast<std::size_t>(written))} : written < 0 && errno == EINTR ? std::optional{remaining} : std::nullopt;
        };
        auto remaining = std::optional{std::string_view{static_cast<const char*>(record.bytes), record.length}};
        while (remaining && !remaining->empty()) {
            remaining = append(*remaining);
        }
        return remaining.has_value();
    };
    return descriptor >= 0 && write_all();
}

auto refuse(const Config& cfg, NSString* const line) -> void {
    NSString* const flattened = [[line componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
    NSData* const record = [[flattened stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    const bool recorded = record != nil && appended(cfg.alerts, record);
    NSString* const message = recorded ? flattened : [NSString stringWithFormat:@"Could not append refusal to %@: %@", cfg.alerts, flattened];
    os_log_with_type(OS_LOG_DEFAULT, recorded ? OS_LOG_TYPE_DEFAULT : OS_LOG_TYPE_ERROR, "%{public}@", message);
}

auto refuse_transform(ProcessApplicationTransformState state) noexcept -> OSStatus {
    os_log_error(OS_LOG_DEFAULT, "Refused TransformProcessType(%u)", static_cast<unsigned int>(state));
    return noErr;
}

auto collect_texts(NSView* const view, NSMutableArray<NSString*>* const texts) -> void {
    NSString* const text = [view isKindOfClass:NSTextField.class] ? static_cast<NSTextField*>(view).stringValue : nil;
    std::ranges::for_each(text.length != 0U ? std::optional{text} : std::nullopt, [texts](NSString* value) { [texts addObject:value]; });
    [view.subviews enumerateObjectsUsingBlock:^(NSView* child, NSUInteger, BOOL*) {
        collect_texts(child, texts);
    }];
}

auto refuse_window(const Config& cfg, NSString* const kind, NSWindow* const window) -> void {
    contain([&cfg, kind, window] {
        NSMutableArray<NSString*>* const texts = [NSMutableArray array];
        collect_texts(window.contentView, texts);
        refuse(cfg, [NSString stringWithFormat:@"%@ refused: %@ '%@' %@", kind, NSStringFromClass(window.class), window.title, [texts componentsJoinedByString:@" | "]]);
    });
}

auto refuse_alert(const Config& cfg, NSAlert* const alert) -> void {
    contain([&cfg, alert] { refuse(cfg, [NSString stringWithFormat:@"alert refused: %@ | %@", alert.messageText, alert.informativeText]); });
}

auto abort_sheet(const Config& cfg, void (^ _Nullable completion)(NSModalResponse)) -> void {
    const Config* const active = &cfg;
    std::ranges::for_each(completion != nil ? std::optional{completion} : std::nullopt, [active](auto callback) {
        dispatch_async(dispatch_get_main_queue(), ^{
            try {
                callback(NSModalResponseAbort);
            } catch (...) {
                contain([active] { refuse(*active, @"sheet cancellation callback failed"); });
            }
        });
    });
}

auto abort_sheet(const Config& cfg, id sheet, id _Nullable delegate, SEL _Nullable did_end, void* _Nullable context) -> void {
    void (^ const _Nullable completed)(NSModalResponse) = delegate != nil && did_end != nullptr
        ? ^(NSModalResponse response) {
            std::bit_cast<void (*)(id, SEL, id, NSModalResponse, void*)>(&objc_msgSend)(delegate, did_end, sheet, response, context);
        }
        : nil;
    abort_sheet(cfg, completed);
}

// --- [HOOKS]

template <typename Prepare>
struct Hook {
    Method _Nullable method;
    Prepare prepare;
};

struct Discard {
    static auto operator()(IMP implementation) noexcept -> void { imp_removeBlock(implementation); }
};

struct Replacement {
    Class owner;
    SEL selector;
    Method _Nonnull method;
    std::unique_ptr<std::remove_pointer_t<IMP>, Discard> implementation;

    auto install() -> void { class_replaceMethod(owner, selector, implementation.release(), method_getTypeEncoding(method)); }
};

template <typename Receiver, typename Result, typename... Arguments, typename Body>
auto hook(Class owner, SEL selector, Body body) {
    return Hook{.method = class_getInstanceMethod(owner, selector), .prepare = [owner, selector, body](Method _Nonnull method) {
                    const auto original = std::bit_cast<Result (*)(Receiver, SEL, Arguments...)>(method_getImplementation(method));
                    const auto replacement = imp_implementationWithBlock(^Result(Receiver receiver, Arguments... arguments) {
                        const auto call = [=](Arguments... passed) { return std::invoke(original, receiver, selector, passed...); };
                        const auto cfg = Background::configuration();
                        return cfg ? std::invoke(body, *cfg, receiver, call, arguments...) : call(arguments...);
                    });
                    return Replacement{.owner = owner, .selector = selector, .method = method, .implementation = std::unique_ptr<std::remove_pointer_t<IMP>, Discard>{replacement}};
                }};
}

auto document_class(NSArray<NSDictionary<NSString*, id>*>* rows, auto matches) -> Class {
    auto classes = std::views::indices(rows.count) | std::views::transform([rows, matches](NSUInteger index) -> std::optional<Class> {
        NSDictionary<NSString*, id>* const row = rows[index];
        NSString* const name = row[@"NSDocumentClass"];
        const Class document = name != nil && matches(row) ? NSClassFromString(name) : Nil;
        return [document isSubclassOfClass:NSDocument.class] ? std::optional{document} : std::nullopt;
    }) | std::views::join;
    const auto found = classes.begin();
    return found == classes.end() ? Nil : *found;
}

auto extension_tags(NSArray<NSDictionary<NSString*, id>*>* declarations, NSString* type) -> NSArray<NSString*>* {
    const NSUInteger entry = [declarations indexOfObjectPassingTest:^BOOL(NSDictionary<NSString*, id>* row, NSUInteger, BOOL*) {
        NSString* const identifier = row[@"UTTypeIdentifier"];
        return [identifier isEqualToString:type];
    }];
    NSDictionary<NSString*, id>* const specification = declarations != nil && entry != NSNotFound ? declarations[entry][@"UTTypeTagSpecification"] : nil;
    NSObject* const tags = specification[@"public.filename-extension"];
    return [tags isKindOfClass:NSString.class] ? @[ static_cast<NSString*>(tags) ] : [tags isKindOfClass:NSArray.class] ? static_cast<NSArray<NSString*>*>(tags) : nil;
}

auto document_class(NSString* type) -> Class {
    const auto* const host = Background::host_bundle();
    NSDictionary<NSString*, id>* const info = host != nullptr ? host->info : nil;
    NSArray<NSDictionary<NSString*, id>*>* const rows = info[@"CFBundleDocumentTypes"];
    const auto through_extensions = [type, info, rows] {
        NSArray<NSString*>* const exported = extension_tags(info[@"UTExportedTypeDeclarations"], type);
        NSArray<NSString*>* const extensions = exported != nil ? exported : extension_tags(info[@"UTImportedTypeDeclarations"], type);
        return extensions.count == 0U ? Nil : document_class(rows, [extensions](NSDictionary<NSString*, id>* row) {
            NSArray<NSString*>* const legacy = row[@"CFBundleTypeExtensions"];
            NSArray<NSString*>* const identifiers = row[@"LSItemContentTypes"];
            return identifiers.count == 0U && legacy.count != 0U && [legacy indexOfObjectPassingTest:^BOOL(NSString* candidate, NSUInteger, BOOL*) {
                return [extensions indexOfObjectPassingTest:^BOOL(NSString* ext, NSUInteger, BOOL*) { return [candidate caseInsensitiveCompare:ext] == NSOrderedSame; }] != NSNotFound;
            }] != NSNotFound;
        });
    };
    const Class exact = document_class(rows, [type](NSDictionary<NSString*, id>* row) {
        NSString* const name = row[@"CFBundleTypeName"];
        NSArray<NSString*>* const identifiers = row[@"LSItemContentTypes"];
        return [name isEqualToString:type] || [identifiers containsObject:type];
    });
    return exact != Nil ? exact : through_extensions();
}

auto text_of(std::string_view bytes) -> NSString* _Nullable { return bytes.empty() ? nil : [[NSString alloc] initWithBytes:bytes.data() length:bytes.size() encoding:NSUTF8StringEncoding]; }

auto Background::install(std::string_view preferences, std::string_view alerts) -> bool {
    NSString* const domain = text_of(preferences);
    NSString* const alerts_path = text_of(alerts);
    const auto activate = [&] {
        os_unfair_lock_lock(&installation);
        const boost::scope::scope_exit unlock{[] noexcept { os_unfair_lock_unlock(&installation); }};
        const auto active = configuration();
        return active ? [active->domain isEqualToString:domain] && [active->alerts isEqualToString:alerts_path] : apply(domain, alerts_path);
    };
    return domain != nil && alerts_path != nil && activate();
}

auto Background::apply(NSString* domain, NSString* alerts) -> bool {
    const auto order_selector = @selector(orderWindow:relativeTo:);
    const auto order = std::bit_cast<void (*)(NSWindow*, SEL, NSWindowOrderingMode, NSInteger)>(class_getMethodImplementation(NSWindow.class, order_selector));
    const auto hide = [order, order_selector](NSWindow* window) {
        std::ranges::for_each([window isKindOfClass:MRDocumentWindow.class] ? std::optional{window} : std::nullopt, [&](NSWindow* document) {
            document.alphaValue = 0;
            document.ignoresMouseEvents = YES;
            order(document, order_selector, NSWindowBelow, 0);
        });
    };
    const auto refuse_sheet = [](const Config& cfg, NSWindow*, auto, NSWindow* sheet, void (^ _Nullable completion)(NSModalResponse)) {
        refuse_window(cfg, @"sheet", sheet);
        abort_sheet(cfg, completion);
    };
    const auto hooks = std::make_tuple(hook<id, NSUserDefaults*>(object_getClass(NSUserDefaults.class), @selector(standardUserDefaults), [](const Config& cfg, id, auto) { return cfg.suite; }),
        hook<NSUserDefaults*, NSDictionary<NSString*, id>* _Nullable, NSString*>(NSUserDefaults.class,
            @selector(persistentDomainForName:),
            [](const Config& cfg, NSUserDefaults*, auto original, NSString* name) { return original(redirected(cfg, name)); }),
        hook<NSUserDefaults*, void, NSDictionary<NSString*, id>*, NSString*>(NSUserDefaults.class,
            @selector(setPersistentDomain:forName:),
            [](const Config& cfg, NSUserDefaults*, auto original, NSDictionary<NSString*, id>* values, NSString* name) { original(values, redirected(cfg, name)); }),
        hook<NSUserDefaults*, void, NSString*>(NSUserDefaults.class,
            @selector(removePersistentDomainForName:),
            [](const Config& cfg, NSUserDefaults*, auto original, NSString* name) { original(redirected(cfg, name)); }),
        hook<NSUserDefaults*, BOOL, NSString*, NSString*>(NSUserDefaults.class,
            @selector(objectIsForcedForKey:inDomain:),
            [](const Config& cfg, NSUserDefaults*, auto original, NSString* key, NSString* name) { return original(key, redirected(cfg, name)); }),
        hook<NSWindow*, void, NSWindowOrderingMode, NSInteger>(NSWindow.class,
            order_selector,
            [hide](const Config&, NSWindow* window, auto original, NSWindowOrderingMode place, NSInteger relative) { place == NSWindowOut ? original(place, relative) : hide(window); }),
        hook<NSWindow*, void>(NSWindow.class, @selector(orderFrontRegardless), [hide](const Config&, NSWindow* window, auto) { hide(window); }),
        hook<NSWindow*, void, id>(NSWindow.class, @selector(makeKeyAndOrderFront:), [hide](const Config&, NSWindow* window, auto, id) { hide(window); }),
        hook<NSWindow*, void, BOOL>(NSWindow.class, @selector(setIsVisible:), [hide](const Config&, NSWindow* window, auto original, BOOL visible) { visible ? hide(window) : original(visible); }),
        hook<NSWindow*, void, NSWindow*, void (^ _Nullable)(NSModalResponse)>(NSWindow.class, @selector(beginSheet:completionHandler:), refuse_sheet),
        hook<NSWindow*, void, NSWindow*, void (^ _Nullable)(NSModalResponse)>(NSWindow.class, @selector(beginCriticalSheet:completionHandler:), refuse_sheet),
        hook<NSApplication*, BOOL, NSApplicationActivationPolicy>(NSApplication.class,
            @selector(setActivationPolicy:),
            [](const Config&, NSApplication*, auto original, NSApplicationActivationPolicy requested_policy) {
                const BOOL applied = NSThread.isMainThread ? original(NSApplicationActivationPolicyProhibited) : NO;
                return requested_policy == NSApplicationActivationPolicyProhibited ? applied : NO;
            }),
        hook<NSApplication*, void, BOOL>(NSApplication.class, @selector(activateIgnoringOtherApps:), [](const Config&, NSApplication*, auto, BOOL) {}),
        hook<NSApplication*, void>(NSApplication.class, @selector(activate), [](const Config&, NSApplication*, auto) {}),
        hook<NSApplication*, void, id>(NSApplication.class, @selector(unhide:), [](const Config&, NSApplication*, auto, id) {}),
        hook<NSApplication*, void>(NSApplication.class, @selector(unhideWithoutActivation), [](const Config&, NSApplication*, auto) {}),
        hook<NSApplication*, NSModalResponse, NSWindow*>(NSApplication.class,
            @selector(runModalForWindow:),
            [](const Config& cfg, NSApplication*, auto, NSWindow* window) {
                refuse_window(cfg, @"modal window", window);
                return NSModalResponseAbort;
            }),
        hook<NSApplication*, void, NSWindow*, NSWindow*, id _Nullable, SEL _Nullable, void* _Nullable>(NSApplication.class,
            @selector(beginSheet:modalForWindow:modalDelegate:didEndSelector:contextInfo:),
            [](const Config& cfg, NSApplication*, auto, NSWindow* sheet, NSWindow*, id _Nullable delegate, SEL _Nullable did_end, void* _Nullable context) {
                refuse_window(cfg, @"sheet", sheet);
                abort_sheet(cfg, sheet, delegate, did_end, context);
            }),
        hook<NSApplication*, NSModalResponse, NSModalSession>(NSApplication.class,
            @selector(runModalSession:),
            [](const Config&, NSApplication*, auto original, NSModalSession session) { return Background::license_progress ? original(session) : NSModalResponseAbort; }),
        hook<NSRunningApplication*, BOOL, NSApplicationActivationOptions>(
            NSRunningApplication.class, @selector(activateWithOptions:), [](const Config&, NSRunningApplication*, auto, NSApplicationActivationOptions) { return NO; }),
        hook<NSRunningApplication*, BOOL, NSRunningApplication*, NSApplicationActivationOptions>(NSRunningApplication.class,
            @selector(activateFromApplication:options:),
            [](const Config&, NSRunningApplication*, auto, NSRunningApplication*, NSApplicationActivationOptions) { return NO; }),
        hook<NSAlert*, NSModalResponse>(NSAlert.class,
            @selector(runModal),
            [](const Config& cfg, NSAlert* alert, auto) {
                refuse_alert(cfg, alert);
                return NSModalResponseAbort;
            }),
        hook<NSAlert*, void, NSWindow*, void (^ _Nullable)(NSModalResponse)>(NSAlert.class,
            @selector(beginSheetModalForWindow:completionHandler:),
            [](const Config& cfg, NSAlert* alert, auto, NSWindow*, void (^ _Nullable completion)(NSModalResponse)) {
                refuse_alert(cfg, alert);
                abort_sheet(cfg, completion);
            }),
        hook<NSAlert*, void, NSWindow*, id _Nullable, SEL _Nullable, void* _Nullable>(NSAlert.class,
            @selector(beginSheetModalForWindow:modalDelegate:didEndSelector:contextInfo:),
            [](const Config& cfg, NSAlert* alert, auto, NSWindow*, id _Nullable delegate, SEL _Nullable did_end, void* _Nullable context) {
                refuse_alert(cfg, alert);
                abort_sheet(cfg, alert, delegate, did_end, context);
            }),
        hook<NSDocumentController*, Class, NSString*>(NSDocumentController.class,
            @selector(documentClassForType:),
            [](const Config&, NSDocumentController*, auto original, NSString* type) {
                const Class named = original(type);
                return named != Nil ? named : document_class(type);
            }),
        hook<NSApplication*, NSApplication* _Nonnull, NSWindow* _Nonnull, NSWindow* _Nullable>(NSApplication.class,
            @selector(_orderFrontModalWindow:relativeToWindow:),
            [](const Config& cfg, NSApplication* app, auto, NSWindow* _Nonnull window, NSWindow* _Nullable) {
                std::ranges::for_each(Background::license_progress ? std::nullopt : std::optional{window}, [&](NSWindow* refused) { refuse_window(cfg, @"modal session", refused); });
                return app;
            }));
    return order != nullptr && std::apply([](const auto&... held) { return ((held.method != nullptr) && ...); }, hooks) && [&] {
        NSUserDefaults* const suite = [[NSUserDefaults alloc] initWithSuiteName:domain];
        return suite != nil && [&] {
            auto cfg = std::make_unique<Config>(Config{.domain = domain, .process = NSProcessInfo.processInfo.processName, .bundle = NSBundle.mainBundle.bundleIdentifier, .suite = suite, .alerts = alerts});
            auto replacements = std::apply([](const auto&... held) { return std::array{held.prepare(static_cast<Method _Nonnull>(held.method))...}; }, hooks);
            return std::ranges::all_of(replacements, [](const Replacement& held) { return held.implementation != nullptr; }) && [&] {
                std::ranges::for_each(replacements, &Replacement::install);
                config.store(cfg.release(), std::memory_order_release);
                return true;
            }();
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
    Interposition<decltype(CFPreferencesCopyMultiple)> copy_multiple{redirection<CFPreferencesCopyMultiple, 1>};
    Interposition<decltype(CFPreferencesSetMultiple)> set_multiple{redirection<CFPreferencesSetMultiple, 2>};
    Interposition<decltype(CFPreferencesAddSuitePreferencesToApp)> add_suite{redirection<CFPreferencesAddSuitePreferencesToApp, 0, 1>};
    Interposition<decltype(CFPreferencesRemoveSuitePreferencesFromApp)> remove_suite{redirection<CFPreferencesRemoveSuitePreferencesFromApp, 0, 1>};
    Interposition<decltype(CFPreferencesAppValueIsForced)> forced{redirection<CFPreferencesAppValueIsForced, 1>};
    Interposition<decltype(CFPreferencesSynchronize)> synchronize{redirection<CFPreferencesSynchronize, 0>};
    Interposition<decltype(CFPreferencesCopyKeyList)> copy_key_list{redirection<CFPreferencesCopyKeyList, 0>};
    Interposition<decltype(TransformProcessType)> transform_process_type{
        .replacement = [](const ProcessSerialNumber* const process, const ProcessApplicationTransformState state) -> OSStatus {
            return state == kProcessTransformToBackgroundApplication || !Background::configuration() ? TransformProcessType(process, state) : refuse_transform(state);
        },
        .original = TransformProcessType
    };
} interposed{};

extern "C" bool background_install(const char* const preferences, const char* const alerts) noexcept {
    @autoreleasepool {
        return contain(false, [preferences, alerts] {
            return preferences != nullptr && alerts != nullptr && Background::install(static_cast<const char* _Nonnull>(preferences), static_cast<const char* _Nonnull>(alerts));
        });
    }
}

extern "C" void background_license_progress_set(const std::int32_t active) noexcept { Background::license_progress = active != 0; }
