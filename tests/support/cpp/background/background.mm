#import <AppKit/NSAlert.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSDocumentController.h>
#import <AppKit/NSRunningApplication.h>
#import <AppKit/NSTextField.h>
#import <AppKit/NSView.h>
#import <AppKit/NSWindow.h>
#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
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
#import <SPI/app_kit.h>
#import <objc/runtime.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <tuple>
#include <type_traits>

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_runtime_visible))
@interface MRDocumentWindow : NSWindow
@end

@interface NSBundle (MRAdditions)
+ (NSBundle*)rhinoApplicationBundle;
@end

extern "C" {
void rasm_background_install(const char* preferences, const char* alerts) noexcept;
void rasm_background_license_progress_set(std::int32_t active) noexcept;
}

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

void rasm_background_install(const char* const preferences, const char* const alerts) noexcept {
    NSString* const domain = @(preferences);
    objc_setAssociatedObject(NSUserDefaults.class, &domain_key, domain, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(NSUserDefaults.class, &application_key, NSProcessInfo.processInfo.processName, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(NSUserDefaults.class, &suite_key, [[NSUserDefaults alloc] initWithSuiteName:domain], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(NSApplication.class, &alerts_key, @(alerts), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
        Exchange{.owner = NSApplication.class, .original = @selector(_orderFrontModalWindow:relativeToWindow:), .replacement = @selector(rasm_orderFrontModalWindow:relativeToWindow:)},
        Exchange{.owner = NSApplication.class, .original = @selector(runModalSession:), .replacement = @selector(rasm_runModalSession:)},
        Exchange{.owner = NSRunningApplication.class, .original = @selector(activateWithOptions:), .replacement = @selector(rasm_activateWithOptions:)},
        Exchange{.owner = NSAlert.class, .original = @selector(runModal), .replacement = @selector(rasm_runModal)},
        Exchange{.owner = NSDocumentController.class, .original = @selector(documentClassForType:), .replacement = @selector(rasm_documentClassForType:)},
    };
    std::ranges::for_each(exchanges, [](const Exchange& exchange) {
        auto* const original = class_getInstanceMethod(exchange.owner, exchange.original);
        auto* const replacement = class_getInstanceMethod(exchange.owner, exchange.replacement);
        if (original == nullptr || replacement == nullptr) {
            __builtin_verbose_trap("background", "AppKit lacks a method the background library replaces");
        }
        method_exchangeImplementations(original, replacement);
    });
}

void rasm_background_license_progress_set(const std::int32_t active) noexcept {
    objc_setAssociatedObject(NSThread.currentThread, &license_progress_key, active == 0 ? nil : @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
