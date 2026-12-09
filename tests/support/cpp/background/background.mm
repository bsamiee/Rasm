#import <AppKit/NSAlert.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSDocument.h>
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
#import <Foundation/NSURL.h>
#import <Foundation/NSUserDefaults.h>
#import <SPI/app_kit.h>
#import <objc/runtime.h>

#include <algorithm>
#include <array>
#include <cstdint>

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_runtime_visible))
@interface MRDocument : NSDocument
@end

__attribute__((objc_runtime_visible))
@interface MRDocumentWindow : NSWindow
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
constexpr char document_classes_key{};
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

// --- [PREFERENCES]

auto redirected(const CFStringRef app) -> CFStringRef {
    NSString* const domain = objc_getAssociatedObject(NSUserDefaults.class, &domain_key);
    NSString* const application = objc_getAssociatedObject(NSUserDefaults.class, &application_key);
    const auto named = (__bridge NSString*)app;
    return domain != nil && (app == kCFPreferencesCurrentApplication || [application isEqualToString:named] || [named hasPrefix:@"com.mcneel.rhinoceros"]) ? (__bridge CFStringRef)domain : app;
}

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
    NSMutableArray<NSString*>* const texts = [NSMutableArray array];
    if ([view isKindOfClass:NSTextField.class] && static_cast<NSTextField*>(view).stringValue.length > 0) {
        [texts addObject:static_cast<NSTextField*>(view).stringValue];
    }
    for (NSView* const child in view.subviews) {
        NSString* const inner = texts_of(child);
        if (inner.length > 0) {
            [texts addObject:inner];
        }
    }
    return [texts componentsJoinedByString:@" | "];
}

auto refuse_window(NSString* const kind, NSWindow* const window) -> void {
    refuse([NSString stringWithFormat:@"%@ refused: %@ '%@' %@", kind, NSStringFromClass(window.class), window.title, texts_of(window.contentView)]);
}

auto licensing() -> bool { return objc_getAssociatedObject(NSThread.currentThread, &license_progress_key) != nil; }

// --- [DOCUMENTS]

auto document_classes() -> NSDictionary<NSString*, NSString*>* {
    NSDictionary<NSString*, NSString*>* const held = objc_getAssociatedObject(NSDocumentController.class, &document_classes_key);
    NSURL* const app = [NSBundle bundleForClass:MRDocument.class].bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
    if (held != nil || app == nil) {
        return held;
    }
    NSMutableDictionary<NSString*, NSString*>* const table = [NSMutableDictionary dictionary];
    for (NSDictionary<NSString*, NSString*>* const row in [NSBundle bundleWithURL:app].infoDictionary[@"CFBundleDocumentTypes"]) {
        NSString* const type = row[@"CFBundleTypeName"];
        NSString* const declared = row[@"NSDocumentClass"];
        if (type != nil && declared != nil) {
            table[type] = declared;
        }
    }
    objc_setAssociatedObject(NSDocumentController.class, &document_classes_key, table, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return table;
}

// --- [WINDOWS]

auto order_offscreen(NSWindow* window) -> void;

}

// --- [COMPOSITION] ---------------------------------------------------------------------

@implementation NSUserDefaults (RASMBackground)

+ (NSUserDefaults*)rasm_standardUserDefaults {
    NSUserDefaults* const suite = objc_getAssociatedObject(NSUserDefaults.class, &suite_key);
    return suite == nil ? [self rasm_standardUserDefaults] : suite;
}

@end

@implementation NSWindow (RASMBackground)

- (void)rasm_orderWindow:(NSWindowOrderingMode)place relativeTo:(NSInteger)relative_to {
    if (place == NSWindowOut) {
        [self rasm_orderWindow:place relativeTo:relative_to];
    } else {
        order_offscreen(self);
    }
}

- (void)rasm_orderFrontRegardless {
    order_offscreen(self);
}

- (void)rasm_makeKeyAndOrderFront:(id)sender {
    order_offscreen(self);
}

- (void)rasm_setIsVisible:(BOOL)visible {
    if (visible) {
        order_offscreen(self);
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
    NSString* const name = document_classes()[type];
    const Class declared = name == nil ? Nil : NSClassFromString(name);
    return declared == Nil ? [self rasm_documentClassForType:type] : declared;
}

@end

namespace {

auto order_offscreen(NSWindow* const window) -> void {
    if ([window isKindOfClass:MRDocumentWindow.class]) {
        window.alphaValue = 0;
        window.ignoresMouseEvents = YES;
        [window setFrameOrigin:NSMakePoint(-100000, -100000)];
        [window rasm_orderWindow:NSWindowBelow relativeTo:0];
    }
}

}

[[gnu::used, gnu::section("__DATA,__interpose")]] constexpr struct {
    Interposition<decltype(CFPreferencesCopyAppValue)> copy_app_value{
        .replacement = [](const CFStringRef key, const CFStringRef app) -> CFPropertyListRef { return CFPreferencesCopyAppValue(key, redirected(app)); },
        .original = CFPreferencesCopyAppValue,
    };
    Interposition<decltype(CFPreferencesSetAppValue)> set_app_value{
        .replacement = [](const CFStringRef key, const CFPropertyListRef value, const CFStringRef app) { CFPreferencesSetAppValue(key, value, redirected(app)); },
        .original = CFPreferencesSetAppValue,
    };
    Interposition<decltype(CFPreferencesAppSynchronize)> app_synchronize{
        .replacement = [](const CFStringRef app) { return CFPreferencesAppSynchronize(redirected(app)); },
        .original = CFPreferencesAppSynchronize,
    };
    Interposition<decltype(CFPreferencesGetAppBooleanValue)> get_app_boolean_value{
        .replacement = [](const CFStringRef key, const CFStringRef app, Boolean* const valid) { return CFPreferencesGetAppBooleanValue(key, redirected(app), valid); },
        .original = CFPreferencesGetAppBooleanValue,
    };
    Interposition<decltype(CFPreferencesGetAppIntegerValue)> get_app_integer_value{
        .replacement = [](const CFStringRef key, const CFStringRef app, Boolean* const valid) { return CFPreferencesGetAppIntegerValue(key, redirected(app), valid); },
        .original = CFPreferencesGetAppIntegerValue,
    };
    Interposition<decltype(CFPreferencesCopyValue)> copy_value{
        .replacement = [](const CFStringRef key, const CFStringRef app, const CFStringRef user, const CFStringRef host) -> CFPropertyListRef {
            return CFPreferencesCopyValue(key, redirected(app), user, host);
        },
        .original = CFPreferencesCopyValue,
    };
    Interposition<decltype(CFPreferencesSetValue)> set_value{
        .replacement =
            [](const CFStringRef key, const CFPropertyListRef value, const CFStringRef app, const CFStringRef user, const CFStringRef host) {
                CFPreferencesSetValue(key, value, redirected(app), user, host);
            },
        .original = CFPreferencesSetValue,
    };
    Interposition<decltype(CFPreferencesSynchronize)> synchronize{
        .replacement = [](const CFStringRef app, const CFStringRef user, const CFStringRef host) { return CFPreferencesSynchronize(redirected(app), user, host); },
        .original = CFPreferencesSynchronize,
    };
    Interposition<decltype(CFPreferencesCopyKeyList)> copy_key_list{
        .replacement = [](const CFStringRef app, const CFStringRef user, const CFStringRef host) { return CFPreferencesCopyKeyList(redirected(app), user, host); },
        .original = CFPreferencesCopyKeyList,
    };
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
