#import <AppKit/AppKit.h>
#import <AppKit/NSWindowScripting.h>
#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CFPreferences.h>
#include <CoreFoundation/CFString.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <os/lock.h>
#include <os/log.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

#ifdef BACKGROUND_EMBEDDED
#include "background.h"
#import "background_spi.hpp"
#endif

NS_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

// --- [INTERFACES]

__attribute__((objc_runtime_visible))
@interface MRDocumentWindow : NSWindow
@end

#ifndef BACKGROUND_EMBEDDED
@interface NSApplication (ModalWindowOrdering)
- (nonnull instancetype)_orderFrontModalWindow:(nonnull NSWindow*)window relativeToWindow:(nullable NSWindow*)relative_window;
@end
#endif

@interface NSBundle (MRAdditions)
+ (nullable NSBundle*)rhinoApplicationBundle;
@end

// --- [STRUCTURES]

struct Background_profile {
    NSString* domain;
    NSString* alerts;
    NSString* process;
    NSString* _Nullable bundle_identifier;
    NSUserDefaults* defaults;
};

struct Host_application {
    NSString* _Nullable identifier;
    NSDictionary<NSString*, id>* _Nullable info;
};

struct Installation {
    struct Background_profile profile;
    _Atomic(const struct Background_profile* _Nullable) published;
    os_unfair_lock lock;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SYNCHRONIZATION]

static bool contain(void(NS_NOESCAPE ^ work)()) {
    @try {
        work();
        return true;
    } @catch (...) {
        return false;
    }
}

static bool locked(os_unfair_lock* lock, void(NS_NOESCAPE ^ work)()) {
    const bool completed = contain(^{
        os_unfair_lock_lock(lock);
        work();
    });
    os_unfair_lock_unlock(lock);
    return completed;
}

// --- [PROFILE]

static struct Installation* installation() {
    static struct Installation state = {.lock = OS_UNFAIR_LOCK_INIT};
    return &state;
}

static const struct Background_profile* _Nullable active_profile() { return atomic_load_explicit(&installation()->published, memory_order_acquire); }

// --- [BUNDLE]

static const struct Host_application* _Nullable host_application() {
    static struct {
        struct Host_application value;
        _Atomic(const struct Host_application* _Nullable) published;
        os_unfair_lock lock;
    } cache = {.lock = OS_UNFAIR_LOCK_INIT};

    static thread_local bool resolving;
    const struct Host_application* const resolved = atomic_load_explicit(&cache.published, memory_order_acquire);
    if (resolved != nullptr || resolving) {
        return resolved;
    }

    resolving = true;
    @autoreleasepool {
        const bool loaded = locked(&cache.lock, ^{
            const struct Host_application* const cached = atomic_load_explicit(&cache.published, memory_order_relaxed);
            NSBundle* const bundle = cached == nullptr && [NSBundle respondsToSelector:@selector(rhinoApplicationBundle)] ? NSBundle.rhinoApplicationBundle : nil;
            if (bundle != nil) {
                NSString* const identifier = bundle.bundleIdentifier;
                NSDictionary<NSString*, id>* const info = bundle.infoDictionary;
                cache.value = (struct Host_application){.identifier = identifier, .info = info};
                atomic_store_explicit(&cache.published, &cache.value, memory_order_release);
            }
        });
        resolving = false;
        if (!loaded) {
            os_log_error(OS_LOG_DEFAULT, "Could not resolve the embedded application bundle");
        }
    }
    return atomic_load_explicit(&cache.published, memory_order_acquire);
}

// --- [PREFERENCES]

static bool matches_bundle_identifier(CFStringRef app, NSString* _Nullable identifier) { return identifier != nil && CFEqual(app, (__bridge CFStringRef)identifier) != 0U; }

static CFStringRef preference_domain(const struct Background_profile* _Nullable profile, CFStringRef app) {
    if (profile != nullptr && app != nullptr && app != kCFPreferencesAnyApplication && CFEqual(app, (__bridge CFStringRef)profile->domain) == 0U) {
        const bool current_app = app == kCFPreferencesCurrentApplication || CFEqual(app, (__bridge CFStringRef)profile->process) != 0U || matches_bundle_identifier(app, profile->bundle_identifier);
        const struct Host_application* const host = current_app ? nullptr : host_application();
        return current_app || (host != nullptr && matches_bundle_identifier(app, host->identifier)) ? (__bridge CFStringRef)profile->domain : app;
    }
    return app;
}

static NSString* redirected_name(const struct Background_profile* profile, NSString* name) { return (__bridge NSString*)preference_domain(profile, (__bridge CFStringRef)name); }

#define PREFERENCES(ENTRY) \
    ENTRY(copy_app_value, CFPreferencesCopyAppValue, CFPropertyListRef _Nullable, CF_RETURNS_RETAINED, return, (CFStringRef key, CFStringRef app), (key, preference_domain(profile, app))) \
    ENTRY(set_app_value, CFPreferencesSetAppValue, void, , , (CFStringRef key, CFPropertyListRef _Nullable value, CFStringRef app), (key, value, preference_domain(profile, app))) \
    ENTRY(sync_app, CFPreferencesAppSynchronize, Boolean, , return, (CFStringRef app), (preference_domain(profile, app))) \
    ENTRY(get_app_boolean, CFPreferencesGetAppBooleanValue, Boolean, , return, (CFStringRef key, CFStringRef app, Boolean* _Nullable valid), (key, preference_domain(profile, app), valid)) \
    ENTRY(get_app_integer, CFPreferencesGetAppIntegerValue, CFIndex, , return, (CFStringRef key, CFStringRef app, Boolean* _Nullable valid), (key, preference_domain(profile, app), valid)) \
    ENTRY(copy_value, \
        CFPreferencesCopyValue, \
        CFPropertyListRef _Nullable, \
        CF_RETURNS_RETAINED, \
        return, \
        (CFStringRef key, CFStringRef app, CFStringRef user, CFStringRef host), \
        (key, preference_domain(profile, app), user, host)) \
    ENTRY(set_value, \
        CFPreferencesSetValue, \
        void, \
        , \
        , \
        (CFStringRef key, CFPropertyListRef _Nullable value, CFStringRef app, CFStringRef user, CFStringRef host), \
        (key, value, preference_domain(profile, app), user, host)) \
    ENTRY(copy_multiple, \
        CFPreferencesCopyMultiple, \
        CFDictionaryRef, \
        CF_RETURNS_RETAINED, \
        return, \
        (CFArrayRef _Nullable keys, CFStringRef app, CFStringRef user, CFStringRef host), \
        (keys, preference_domain(profile, app), user, host)) \
    ENTRY(set_multiple, \
        CFPreferencesSetMultiple, \
        void, \
        , \
        , \
        (CFDictionaryRef _Nullable values, CFArrayRef _Nullable removed, CFStringRef app, CFStringRef user, CFStringRef host), \
        (values, removed, preference_domain(profile, app), user, host)) \
    ENTRY(add_suite, CFPreferencesAddSuitePreferencesToApp, void, , , (CFStringRef app, CFStringRef suite), (preference_domain(profile, app), preference_domain(profile, suite))) \
    ENTRY(remove_suite, CFPreferencesRemoveSuitePreferencesFromApp, void, , , (CFStringRef app, CFStringRef suite), (preference_domain(profile, app), preference_domain(profile, suite))) \
    ENTRY(is_app_value_forced, CFPreferencesAppValueIsForced, Boolean, , return, (CFStringRef key, CFStringRef app), (key, preference_domain(profile, app))) \
    ENTRY(sync, CFPreferencesSynchronize, Boolean, , return, (CFStringRef app, CFStringRef user, CFStringRef host), (preference_domain(profile, app), user, host)) \
    ENTRY(copy_keys, CFPreferencesCopyKeyList, CFArrayRef _Nullable, CF_RETURNS_RETAINED, return, (CFStringRef app, CFStringRef user, CFStringRef host), (preference_domain(profile, app), user, host))

#define REDIRECT_PREFERENCES(name, function, result, ownership, yield, parameters, arguments) \
    static ownership result redirect_##name parameters { \
        const struct Background_profile* const profile = active_profile(); \
        yield function arguments; \
    }

PREFERENCES(REDIRECT_PREFERENCES)
#undef REDIRECT_PREFERENCES

// --- [REFUSALS]

static NSError* _Nullable append_refusal(NSString* path, NSData* record) {
    const int descriptor = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, S_IRUSR | S_IWUSR);
    if (descriptor >= 0) {
        NSFileHandle* const target = [[NSFileHandle alloc] initWithFileDescriptor:descriptor closeOnDealloc:YES];
        NSError* writing = nil;
        NSError* closing = nil;
        const BOOL written = [target writeData:record error:&writing];
        const BOOL closed = [target closeAndReturnError:&closing];
        NSError* const failure = writing != nil ? writing : closing;
        return failure != nil || (written && closed) ? failure : [NSError errorWithDomain:NSPOSIXErrorDomain code:EIO userInfo:nil];
    }
    return [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
}

static void write_refusal(NSString* alerts, NSString* description) {
    NSString* const line = [[description componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
    NSData* const bytes = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    NSError* const failure = bytes != nil ? append_refusal(alerts, bytes) : [NSError errorWithDomain:NSPOSIXErrorDomain code:EILSEQ userInfo:nil];
    NSString* const message = failure == nil ? line : [NSString stringWithFormat:@"Could not append refusal to %@ (%@): %@", alerts, failure.localizedDescription, line];
    os_log_with_type(OS_LOG_DEFAULT, failure == nil ? OS_LOG_TYPE_DEFAULT : OS_LOG_TYPE_ERROR, "%{public}@", message);
}

static void record_refusal(const struct Background_profile* profile, NSString* _Nonnull(NS_NOESCAPE ^ _Nonnull describe)()) {
    @autoreleasepool {
        const bool recorded = contain(^{
            NSString* const description = describe();
#ifndef BACKGROUND_EMBEDDED
            const char* const text = description.UTF8String;
            dprintf(STDERR_FILENO, "[background] %s\n", text != nullptr ? text : "");
#endif
            write_refusal(profile->alerts, description);
        });
        if (!recorded) {
            os_log_error(OS_LOG_DEFAULT, "Could not record the refused window");
        }
    }
}

static void report_refusal(const struct Background_profile* profile, NSString* _Nonnull (^_Nonnull describe)(), void (^_Nullable completion)(NSModalResponse)) {
    const bool on_main = NSThread.isMainThread;
    if (on_main) {
        record_refusal(profile, describe);
    }
    if (completion != nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!on_main) {
                record_refusal(profile, describe);
            }
            @autoreleasepool {
                const bool called = contain(^{
                    completion(NSModalResponseAbort);
                });
                if (!called) {
                    record_refusal(profile, ^{
                        return @"sheet cancellation callback failed";
                    });
                }
            }
        });
    } else if (!on_main) {
        dispatch_async(dispatch_get_main_queue(), ^{
            record_refusal(profile, describe);
        });
    }
}

static void collect_text(NSView* _Nullable view, NSMutableArray<NSString*>* labels) {
    NSString* const text = [view isKindOfClass:NSTextField.class] ? ((NSTextField*)view).stringValue : nil;
    if (text.length > 0) {
        [labels addObject:text];
    }
    for (NSView* child in view.subviews) {
        collect_text(child, labels);
    }
}

static void refuse_window(const struct Background_profile* profile, NSString* kind, NSWindow* window, void (^_Nullable completion)(NSModalResponse)) {
    report_refusal(
        profile,
        ^{
            NSMutableArray<NSString*>* const labels = [NSMutableArray array];
            collect_text(window.contentView, labels);
            return [NSString stringWithFormat:@"%@ refused: %@ '%@' %@", kind, NSStringFromClass(window.class), window.title, [labels componentsJoinedByString:@" | "]];
        },
        completion);
}

static void refuse_alert(const struct Background_profile* profile, NSAlert* alert, void (^_Nullable completion)(NSModalResponse)) {
    report_refusal(
        profile,
        ^{
            return [NSString stringWithFormat:@"alert refused: %@ | %@", alert.messageText, alert.informativeText];
        },
        completion);
}

static void (^_Nullable delegate_completion(id sender, id _Nullable delegate, SEL _Nullable selector, void* _Nullable context))(NSModalResponse) {
    if (delegate != nil && selector != nullptr) {
        void (*const send)(id _Nullable, SEL _Nullable, id, NSModalResponse, void* _Nullable) =
            __builtin_bit_cast(void (*)(id _Nullable, SEL _Nullable, id, NSModalResponse, void* _Nullable), &objc_msgSend);
        return ^(NSModalResponse response) {
            send(delegate, selector, sender, response, context);
        };
    }
    return nil;
}

// --- [DOCUMENTS]

static Class _Nullable document_class(NSArray<NSDictionary<NSString*, id>*>* _Nullable rows, BOOL(NS_NOESCAPE ^ _Nonnull matches)(NSDictionary<NSString*, id>* _Nonnull)) {
    for (NSDictionary<NSString*, id>* row in rows) {
        NSString* const name = row[@"NSDocumentClass"];
        const Class document = name != nil && matches(row) ? NSClassFromString(name) : Nil;
        if ([document isSubclassOfClass:NSDocument.class]) {
            return document;
        }
    }
    return Nil;
}

static NSArray<NSString*>* _Nullable extension_tags(NSArray<NSDictionary<NSString*, id>*>* _Nullable declarations, NSString* type) {
    const NSUInteger entry = [declarations indexOfObjectPassingTest:^BOOL(NSDictionary<NSString*, id>* row, NSUInteger index, BOOL* stop) {
        NSString* const identifier = row[@"UTTypeIdentifier"];
        (void)index;
        (void)stop;
        return [identifier isEqualToString:type];
    }];
    NSDictionary<NSString*, id>* const tags = entry != NSNotFound ? declarations[entry][@"UTTypeTagSpecification"] : nil;
    NSObject* const extensions = tags[@"public.filename-extension"];
    return [extensions isKindOfClass:NSString.class] ? @[ (NSString*)extensions ] : [extensions isKindOfClass:NSArray.class] ? (NSArray<NSString*>*)extensions : nil;
}

static Class _Nullable host_document_class(NSString* type) {
    const struct Host_application* const host = host_application();
    NSDictionary<NSString*, id>* const info = host != nullptr ? host->info : nil;
    NSArray<NSDictionary<NSString*, id>*>* const rows = info[@"CFBundleDocumentTypes"];
    const Class named = document_class(rows, ^BOOL(NSDictionary<NSString*, id>* row) {
        NSString* const name = row[@"CFBundleTypeName"];
        NSArray<NSString*>* const identifiers = row[@"LSItemContentTypes"];
        return [name isEqualToString:type] || [identifiers containsObject:type];
    });
    if (named == Nil) {
        NSArray<NSString*>* const exported = extension_tags(info[@"UTExportedTypeDeclarations"], type);
        NSArray<NSString*>* const extensions = exported != nil ? exported : extension_tags(info[@"UTImportedTypeDeclarations"], type);
        return extensions.count == 0 ? Nil : document_class(rows, ^BOOL(NSDictionary<NSString*, id>* row) {
            NSArray<NSString*>* const identifiers = row[@"LSItemContentTypes"];
            NSArray<NSString*>* const legacy = row[@"CFBundleTypeExtensions"];
            return identifiers.count == 0 && legacy.count > 0 && [legacy indexOfObjectPassingTest:^BOOL(NSString* candidate, NSUInteger index, BOOL* stop) {
                (void)index;
                (void)stop;
                return [extensions indexOfObjectPassingTest:^BOOL(NSString* extension, NSUInteger extension_index, BOOL* stop_extension) {
                    (void)extension_index;
                    (void)stop_extension;
                    return [candidate caseInsensitiveCompare:extension] == NSOrderedSame;
                }] != NSNotFound;
            }] != NSNotFound;
        });
    }
    return named;
}

static void order_document_behind(NSWindow* window, SEL selector, IMP _Nullable original) {
    if (original != nullptr && NSThread.isMainThread && [window isKindOfClass:MRDocumentWindow.class]) {
        void (*const order)(NSWindow*, SEL, NSWindowOrderingMode, NSInteger) = __builtin_bit_cast(void (*)(NSWindow*, SEL, NSWindowOrderingMode, NSInteger), original);
        window.alphaValue = 0;
        window.ignoresMouseEvents = YES;
        order(window, selector, NSWindowBelow, 0);
    }
}

// --- [INSTALLATION]

static bool* license_progress() {
    static thread_local bool active;
    return &active;
}

static bool stage_method(NSMutableArray<dispatch_block_t>* staged, Class _Nullable owner, SEL selector, id _Nonnull(NS_NOESCAPE ^ _Nonnull prepare)(SEL, IMP)) {
    Method method = class_getInstanceMethod(owner, selector);
    if (method != nullptr) {
        const char* const encoding = method_getTypeEncoding(method);
        const id replacement = prepare(selector, method_getImplementation(method));
        [staged addObject:[^{
            (void)class_replaceMethod(owner, selector, imp_implementationWithBlock(replacement), encoding);
        } copy]];
        return true;
    }
    os_log_error(OS_LOG_DEFAULT, "Could not install background method %{public}@", NSStringFromSelector(selector));
    return false;
}

#define ARGUMENTS(...) __VA_OPT__(, ) __VA_ARGS__
#define METHOD(owner_class, message, result, receiver_type, parameters, arguments, yield, ...) \
    stage_method(staged, owner_class, @selector(message), ^id(SEL selector, IMP implementation) { \
        result (*const original)(receiver_type, SEL ARGUMENTS parameters) = __builtin_bit_cast(result (*)(receiver_type, SEL ARGUMENTS parameters), implementation); \
        return [^result(receiver_type receiver ARGUMENTS parameters) { \
            const struct Background_profile* const profile = active_profile(); \
            yield(profile != nullptr ? (__VA_ARGS__) : original(receiver, selector ARGUMENTS arguments)); \
        } copy]; \
    })

static bool stage_methods(NSMutableArray<dispatch_block_t>* staged) {
    const SEL order = @selector(orderWindow:relativeTo:);
    const IMP original_order = class_getMethodImplementation(NSWindow.class, order);
    return METHOD(object_getClass(NSUserDefaults.class), standardUserDefaults, NSUserDefaults*, Class, (), (), return, profile->defaults)
           && METHOD(NSUserDefaults.class, persistentDomainForName:, NSDictionary* _Nullable, NSUserDefaults*, (NSString * name), (name), return, (^{
                  NSString* const destination = redirected_name(profile, name);
                  NSDictionary<NSString*, id>* const values = original(receiver, selector, destination);
                  return destination != name && values.count == 0 ? nil : values;
              })())
           && METHOD(NSUserDefaults.class,
               setPersistentDomain:forName:,
               void,
               NSUserDefaults*,
               (NSDictionary * values, NSString * name),
               (values, name),
               ,
               original(receiver, selector, values, redirected_name(profile, name)))
           && METHOD(NSUserDefaults.class, removePersistentDomainForName:, void, NSUserDefaults*, (NSString * name), (name), , original(receiver, selector, redirected_name(profile, name)))
           && METHOD(NSUserDefaults.class,
               objectIsForcedForKey:inDomain:,
               BOOL,
               NSUserDefaults*,
               (NSString * key, NSString * name),
               (key, name),
               return,
               original(receiver, selector, key, redirected_name(profile, name)))
           && METHOD(NSWindow.class,
               orderWindow:relativeTo:,
               void,
               NSWindow*,
               (NSWindowOrderingMode place, NSInteger relative),
               (place, relative),
               ,
               place == NSWindowOut ? original(receiver, selector, place, relative) : order_document_behind(receiver, selector, implementation))
           && METHOD(NSWindow.class, orderFrontRegardless, void, NSWindow*, (), (), , order_document_behind(receiver, order, original_order))
           && METHOD(NSWindow.class, makeKeyAndOrderFront:, void, NSWindow*, (id _Nullable sender), (sender), , order_document_behind(receiver, order, original_order))
           && METHOD(
               NSWindow.class, setIsVisible:, void, NSWindow*, (BOOL visible), (visible), , visible ? order_document_behind(receiver, order, original_order) : original(receiver, selector, visible))
           && METHOD(NSWindow.class,
               beginSheet:completionHandler:,
               void,
               NSWindow*,
               (NSWindow * sheet, void (^_Nullable completion)(NSModalResponse)),
               (sheet, completion),
               ,
               refuse_window(profile, @"sheet", sheet, completion))
           && METHOD(NSWindow.class,
               beginCriticalSheet:completionHandler:,
               void,
               NSWindow*,
               (NSWindow * sheet, void (^_Nullable completion)(NSModalResponse)),
               (sheet, completion),
               ,
               refuse_window(profile, @"sheet", sheet, completion))
           && METHOD(NSApplication.class,
               setActivationPolicy:,
               BOOL,
               NSApplication*,
               (NSApplicationActivationPolicy policy),
               (policy),
               return,
               NSThread.isMainThread && original(receiver, selector, NSApplicationActivationPolicyProhibited) && policy == NSApplicationActivationPolicyProhibited)
           && METHOD(NSApplication.class, activateIgnoringOtherApps:, void, NSApplication*, (BOOL ignoring), (ignoring), , (void)0)
           && METHOD(NSApplication.class, activate, void, NSApplication*, (), (), , (void)0) && METHOD(NSApplication.class, unhide:, void, NSApplication*, (id _Nullable sender), (sender), , (void)0)
           && METHOD(NSApplication.class, unhideWithoutActivation, void, NSApplication*, (), (), , (void)0)
           && METHOD(NSApplication.class, runModalForWindow:, NSModalResponse, NSApplication*, (NSWindow * window), (window), return, (^NSModalResponse {
                  refuse_window(profile, @"modal window", window, nil);
                  return NSModalResponseAbort;
              })())
           && METHOD(NSApplication.class,
               beginSheet:modalForWindow:modalDelegate:didEndSelector:contextInfo:,
               void,
               NSApplication*,
               (NSWindow * sheet, NSWindow* _Nullable parent, id _Nullable delegate, SEL _Nullable completion, void* _Nullable context),
               (sheet, parent, delegate, completion, context),
               ,
               refuse_window(profile, @"sheet", sheet, delegate_completion(sheet, delegate, completion, context)))
           && METHOD(NSApplication.class,
               runModalSession:,
               NSModalResponse,
               NSApplication*,
               (NSModalSession session),
               (session),
               return,
               *license_progress() ? original(receiver, selector, session) : NSModalResponseAbort)
           && METHOD(NSApplication.class,
               _orderFrontModalWindow:relativeToWindow:,
               NSApplication*,
               NSApplication*,
               (NSWindow * window, NSWindow* _Nullable relative),
               (window, relative),
               return,
               (^NSApplication* {
                   if (!*license_progress()) {
                       refuse_window(profile, @"modal session", window, nil);
                   }
                   return receiver;
               })())
           && METHOD(NSRunningApplication.class, activateWithOptions:, BOOL, NSRunningApplication*, (NSApplicationActivationOptions options), (options), return, NO)
           && METHOD(NSRunningApplication.class,
               activateFromApplication:options:,
               BOOL,
               NSRunningApplication*,
               (NSRunningApplication * application, NSApplicationActivationOptions options),
               (application, options),
               return,
               NO)
           && METHOD(NSAlert.class, runModal, NSModalResponse, NSAlert*, (), (), return, (^NSModalResponse {
                  refuse_alert(profile, receiver, nil);
                  return NSModalResponseAbort;
              })())
           && METHOD(NSAlert.class,
               beginSheetModalForWindow:completionHandler:,
               void,
               NSAlert*,
               (NSWindow * window, void (^_Nullable completion)(NSModalResponse)),
               (window, completion),
               ,
               refuse_alert(profile, receiver, completion))
           && METHOD(NSAlert.class,
               beginSheetModalForWindow:modalDelegate:didEndSelector:contextInfo:,
               void,
               NSAlert*,
               (NSWindow * window, id _Nullable delegate, SEL _Nullable completion, void* _Nullable context),
               (window, delegate, completion, context),
               ,
               refuse_alert(profile, receiver, delegate_completion(receiver, delegate, completion, context)))
           && METHOD(NSDocumentController.class, documentClassForType:, Class _Nullable, NSDocumentController*, (NSString * type), (type), return, (^Class _Nullable {
                  const Class document = original(receiver, selector, type);
                  return document != Nil ? document : host_document_class(type);
              })());
}

#undef METHOD
#undef ARGUMENTS

static bool install_profile(struct Installation* state, NSString* domain, NSString* alerts, NSString* process) {
    NSUserDefaults* const defaults = [[NSUserDefaults alloc] initWithSuiteName:domain];
    NSString* const bundle_identifier = NSBundle.mainBundle.bundleIdentifier;
    NSMutableArray<dispatch_block_t>* const staged = [NSMutableArray array];
    if (defaults == nil || !stage_methods(staged)) {
        return false;
    }
    for (dispatch_block_t install in staged) {
        install();
    }
    state->profile = (struct Background_profile){.domain = domain, .alerts = alerts, .process = process, .bundle_identifier = bundle_identifier, .defaults = defaults};
    atomic_store_explicit(&state->published, &state->profile, memory_order_release);
    return true;
}

static NSString* _Nullable utf8_string(const char* _Nullable text) { return text == nullptr ? nil : CFBridgingRelease(CFStringCreateWithCString(kCFAllocatorDefault, text, kCFStringEncodingUTF8)); }

static bool install_background(const char* _Nullable preferences, const char* _Nullable alerts, NSString* _Nonnull(NS_NOESCAPE ^ _Nonnull process)()) {
    struct Installation* const state = installation();
    @autoreleasepool {
        __block bool accepted = false;
        const bool completed = locked(&state->lock, ^{
            NSString* const domain = utf8_string(preferences);
            NSString* const log_path = utf8_string(alerts);
            const struct Background_profile* const installed = active_profile();
            if (domain.length != 0 && log_path.length != 0) {
                if (installed != nullptr) {
                    accepted = [installed->domain isEqualToString:domain] && [installed->alerts isEqualToString:log_path];
                } else {
                    accepted = install_profile(state, domain, log_path, process());
                }
            }
        });
        if (!completed) {
            os_log_error(OS_LOG_DEFAULT, "Could not install the background profile");
        }
        return accepted;
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

static OSStatus replace_process_transform(const ProcessSerialNumber* process, ProcessApplicationTransformState state) {
#ifdef BACKGROUND_EMBEDDED
    const bool permits_activation = active_profile() == nullptr;
#else
    const bool permits_activation = false;
#endif
    if (state == kProcessTransformToBackgroundApplication || permits_activation) {
        return TransformProcessType(process, state);
    }
#ifndef BACKGROUND_EMBEDDED
    dprintf(STDERR_FILENO, "[background] refused TransformProcessType(%u)\n", state);
#endif
    os_log_error(OS_LOG_DEFAULT, "Refused TransformProcessType(%u)", state);
    return noErr;
}

#define INTERPOSE(name, function, ...) {(const void*)redirect_##name, (const void*)function},

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void* _Nonnull replacement;
    const void* _Nonnull original;
} interposed[] = {PREFERENCES(INTERPOSE){(const void*)replace_process_transform, (const void*)TransformProcessType}};

#undef INTERPOSE
#undef PREFERENCES

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#ifdef BACKGROUND_EMBEDDED
bool background_install(const char* _Nullable preferences_domain, const char* _Nullable alert_log_path) {
    return install_background(preferences_domain, alert_log_path, ^{
        return NSProcessInfo.processInfo.processName;
    });
}

void background_license_progress_set(int32_t active) { *license_progress() = active != 0; }
#else
extern void rhino_test_install(const char* _Nullable preferences, const char* _Nullable alerts);
extern void rhino_test_license_progress_set(int32_t active);

void rhino_test_install(const char* _Nullable preferences, const char* _Nullable alerts) {
    const bool installed = install_background(preferences, alerts, ^{
        return NSProcessInfo.processInfo.processName;
    });
    if (!installed) {
        __builtin_verbose_trap("background", "Could not install the isolated host profile");
    }
}

void rhino_test_license_progress_set(int32_t active) { *license_progress() = active != 0; }
#endif

NS_ASSUME_NONNULL_END
