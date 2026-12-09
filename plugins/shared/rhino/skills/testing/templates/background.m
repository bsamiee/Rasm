#import <AppKit/AppKit.h>
#import <objc/runtime.h>

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_runtime_visible))
@interface MRDocument : NSDocument
@end

__attribute__((objc_runtime_visible))
@interface MRDocumentWindow : NSWindow
@end

@interface NSApplication (RhinoTestPrivate)
- (void)_orderFrontModalWindow:(NSWindow*)window relativeToWindow:(NSWindow*)relative;
@end

@interface NSWindow (RhinoTestPrivate)
- (void)setIsVisible:(BOOL)visible;
@end

void rhino_test_install(const char* preferences, const char* alerts);
void rhino_test_license_progress_set(int active);

// --- [CONSTANTS] -----------------------------------------------------------------------

static const char domain_key = 0;
static const char application_key = 0;
static const char suite_key = 0;
static const char alerts_key = 0;
static const char document_classes_key = 0;
static _Thread_local BOOL license_progress;

// --- [OPERATIONS] ----------------------------------------------------------------------

static CFStringRef redirected(CFStringRef app) {
    NSString* domain = objc_getAssociatedObject(NSUserDefaults.class, &domain_key);
    NSString* application = objc_getAssociatedObject(NSUserDefaults.class, &application_key);
    NSString* named = (__bridge NSString*)app;
    return domain != nil && (app == kCFPreferencesCurrentApplication || [application isEqualToString:named] || [named hasPrefix:@"com.mcneel.rhinoceros"]) ? (__bridge CFStringRef)domain : app;
}

static CFPropertyListRef copy_app_value(CFStringRef key, CFStringRef app) { return CFPreferencesCopyAppValue(key, redirected(app)); }

static void set_app_value(CFStringRef key, CFPropertyListRef value, CFStringRef app) { CFPreferencesSetAppValue(key, value, redirected(app)); }

static Boolean app_synchronize(CFStringRef app) { return CFPreferencesAppSynchronize(redirected(app)); }

static Boolean get_app_boolean_value(CFStringRef key, CFStringRef app, Boolean* valid) { return CFPreferencesGetAppBooleanValue(key, redirected(app), valid); }

static CFIndex get_app_integer_value(CFStringRef key, CFStringRef app, Boolean* valid) { return CFPreferencesGetAppIntegerValue(key, redirected(app), valid); }

static CFPropertyListRef copy_value(CFStringRef key, CFStringRef app, CFStringRef user, CFStringRef host) { return CFPreferencesCopyValue(key, redirected(app), user, host); }

static void set_value(CFStringRef key, CFPropertyListRef value, CFStringRef app, CFStringRef user, CFStringRef host) { CFPreferencesSetValue(key, value, redirected(app), user, host); }

static Boolean synchronize(CFStringRef app, CFStringRef user, CFStringRef host) { return CFPreferencesSynchronize(redirected(app), user, host); }

static CFArrayRef copy_key_list(CFStringRef app, CFStringRef user, CFStringRef host) { return CFPreferencesCopyKeyList(redirected(app), user, host); }

static void report(NSString* line) { fprintf(stderr, "[background] %s\n", line.UTF8String); }

static OSStatus transform_process_type(const ProcessSerialNumber* process, ProcessApplicationTransformState state) {
    if (state == kProcessTransformToBackgroundApplication) {
        return TransformProcessType(process, state);
    }
    report([NSString stringWithFormat:@"refused TransformProcessType(%u)", state]);
    return noErr;
}

static void refuse(NSString* line) {
    report(line);
    NSString* alerts = objc_getAssociatedObject(NSApplication.class, &alerts_key);
    FILE* file = alerts == nil ? NULL : fopen(alerts.fileSystemRepresentation, "a");
    if (file == NULL) {
        return;
    }
    fprintf(file, "%s\n", [line stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String);
    fclose(file);
}

static NSString* texts_of(NSView* view) {
    NSMutableArray<NSString*>* texts = [NSMutableArray array];
    if ([view isKindOfClass:NSTextField.class] && ((NSTextField*)view).stringValue.length > 0) {
        [texts addObject:((NSTextField*)view).stringValue];
    }
    for (NSView* child in view.subviews) {
        NSString* inner = texts_of(child);
        if (inner.length > 0) {
            [texts addObject:inner];
        }
    }
    return [texts componentsJoinedByString:@" | "];
}

static void refuse_window(NSString* kind, NSWindow* window) {
    refuse([NSString stringWithFormat:@"%@ refused: %@ '%@' %@", kind, NSStringFromClass(window.class), window.title, texts_of(window.contentView)]);
}

static NSDictionary<NSString*, NSString*>* document_classes(void) {
    NSDictionary<NSString*, NSString*>* held = objc_getAssociatedObject(NSDocumentController.class, &document_classes_key);
    NSURL* app = [NSBundle bundleForClass:MRDocument.class].bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
    if (held != nil || app == nil) {
        return held;
    }
    NSMutableDictionary<NSString*, NSString*>* table = [NSMutableDictionary dictionary];
    for (NSDictionary<NSString*, NSString*>* row in [NSBundle bundleWithURL:app].infoDictionary[@"CFBundleDocumentTypes"]) {
        NSString* type = row[@"CFBundleTypeName"];
        NSString* declared = row[@"NSDocumentClass"];
        if (type != nil && declared != nil) {
            table[type] = declared;
        }
    }
    objc_setAssociatedObject(NSDocumentController.class, &document_classes_key, table, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return table;
}

static void order_offscreen(NSWindow* window);

// --- [COMPOSITION] ---------------------------------------------------------------------

@implementation NSUserDefaults (RhinoTestBackground)

+ (NSUserDefaults*)rhino_test_standardUserDefaults {
    NSUserDefaults* suite = objc_getAssociatedObject(NSUserDefaults.class, &suite_key);
    return suite == nil ? [self rhino_test_standardUserDefaults] : suite;
}

@end

@implementation NSWindow (RhinoTestBackground)

- (void)rhino_test_orderWindow:(NSWindowOrderingMode)place relativeTo:(NSInteger)relative_to {
    if (place == NSWindowOut) {
        [self rhino_test_orderWindow:place relativeTo:relative_to];
    } else {
        order_offscreen(self);
    }
}

- (void)rhino_test_orderFrontRegardless {
    order_offscreen(self);
}

- (void)rhino_test_makeKeyAndOrderFront:(id)sender {
    order_offscreen(self);
}

- (void)rhino_test_setIsVisible:(BOOL)visible {
    if (visible) {
        order_offscreen(self);
    } else {
        [self rhino_test_setIsVisible:visible];
    }
}

@end

@implementation NSApplication (RhinoTestBackground)

- (BOOL)rhino_test_setActivationPolicy:(NSApplicationActivationPolicy)policy {
    return [self rhino_test_setActivationPolicy:NSApplicationActivationPolicyProhibited];
}

- (void)rhino_test_activateIgnoringOtherApps:(BOOL)ignoring {
}

- (void)rhino_test_activate {
}

- (void)rhino_test_unhide:(id)sender {
}

- (void)rhino_test_unhideWithoutActivation {
}

- (NSModalResponse)rhino_test_runModalForWindow:(NSWindow*)window {
    refuse_window(@"modal window", window);
    return NSModalResponseAbort;
}

- (void)rhino_test_orderFrontModalWindow:(NSWindow*)window relativeToWindow:(NSWindow*)relative {
    if (!license_progress) {
        refuse_window(@"modal session", window);
    }
}

- (NSModalResponse)rhino_test_runModalSession:(NSModalSession)session {
    return license_progress ? [self rhino_test_runModalSession:session] : NSModalResponseAbort;
}

@end

@implementation NSRunningApplication (RhinoTestBackground)

- (BOOL)rhino_test_activateWithOptions:(NSApplicationActivationOptions)options {
    return NO;
}

@end

@implementation NSAlert (RhinoTestBackground)

- (NSModalResponse)rhino_test_runModal {
    refuse([NSString stringWithFormat:@"alert refused: %@ | %@", self.messageText, self.informativeText]);
    return NSModalResponseAbort;
}

@end

@implementation NSDocumentController (RhinoTestBackground)

- (nullable Class)rhino_test_documentClassForType:(NSString*)type {
    NSString* name = document_classes()[type];
    Class declared = name == nil ? Nil : NSClassFromString(name);
    return declared == Nil ? [self rhino_test_documentClassForType:type] : declared;
}

@end

static void order_offscreen(NSWindow* window) {
    if ([window isKindOfClass:MRDocumentWindow.class]) {
        window.alphaValue = 0;
        window.ignoresMouseEvents = YES;
        [window setFrameOrigin:NSMakePoint(-100000, -100000)];
        [window rhino_test_orderWindow:NSWindowBelow relativeTo:0];
    }
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void* replacement;
    const void* original;
} interposed[] = {
    {(const void*)copy_app_value, (const void*)CFPreferencesCopyAppValue},
    {(const void*)set_app_value, (const void*)CFPreferencesSetAppValue},
    {(const void*)app_synchronize, (const void*)CFPreferencesAppSynchronize},
    {(const void*)get_app_boolean_value, (const void*)CFPreferencesGetAppBooleanValue},
    {(const void*)get_app_integer_value, (const void*)CFPreferencesGetAppIntegerValue},
    {(const void*)copy_value, (const void*)CFPreferencesCopyValue},
    {(const void*)set_value, (const void*)CFPreferencesSetValue},
    {(const void*)synchronize, (const void*)CFPreferencesSynchronize},
    {(const void*)copy_key_list, (const void*)CFPreferencesCopyKeyList},
    {(const void*)transform_process_type, (const void*)TransformProcessType},
};

static void exchange(Class owner, SEL original, SEL replacement) {
    Method from = class_getInstanceMethod(owner, original);
    Method to = class_getInstanceMethod(owner, replacement);
    if (from == NULL || to == NULL) {
        __builtin_verbose_trap("background", "AppKit lacks a method the background library replaces");
    }
    method_exchangeImplementations(from, to);
}

void rhino_test_install(const char* preferences, const char* alerts) {
    NSString* domain = @(preferences);
    objc_setAssociatedObject(NSUserDefaults.class, &domain_key, domain, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(NSUserDefaults.class, &application_key, NSProcessInfo.processInfo.processName, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(NSUserDefaults.class, &suite_key, [[NSUserDefaults alloc] initWithSuiteName:domain], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(NSApplication.class, &alerts_key, @(alerts), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    exchange(object_getClass(NSUserDefaults.class), @selector(standardUserDefaults), @selector(rhino_test_standardUserDefaults));
    exchange(NSWindow.class, @selector(orderWindow:relativeTo:), @selector(rhino_test_orderWindow:relativeTo:));
    exchange(NSWindow.class, @selector(orderFrontRegardless), @selector(rhino_test_orderFrontRegardless));
    exchange(NSWindow.class, @selector(makeKeyAndOrderFront:), @selector(rhino_test_makeKeyAndOrderFront:));
    exchange(NSWindow.class, @selector(setIsVisible:), @selector(rhino_test_setIsVisible:));
    exchange(NSApplication.class, @selector(setActivationPolicy:), @selector(rhino_test_setActivationPolicy:));
    exchange(NSApplication.class, @selector(activateIgnoringOtherApps:), @selector(rhino_test_activateIgnoringOtherApps:));
    exchange(NSApplication.class, @selector(activate), @selector(rhino_test_activate));
    exchange(NSApplication.class, @selector(unhide:), @selector(rhino_test_unhide:));
    exchange(NSApplication.class, @selector(unhideWithoutActivation), @selector(rhino_test_unhideWithoutActivation));
    exchange(NSApplication.class, @selector(runModalForWindow:), @selector(rhino_test_runModalForWindow:));
    exchange(NSApplication.class, @selector(_orderFrontModalWindow:relativeToWindow:), @selector(rhino_test_orderFrontModalWindow:relativeToWindow:));
    exchange(NSApplication.class, @selector(runModalSession:), @selector(rhino_test_runModalSession:));
    exchange(NSRunningApplication.class, @selector(activateWithOptions:), @selector(rhino_test_activateWithOptions:));
    exchange(NSAlert.class, @selector(runModal), @selector(rhino_test_runModal));
    exchange(NSDocumentController.class, @selector(documentClassForType:), @selector(rhino_test_documentClassForType:));
}

void rhino_test_license_progress_set(int active) { license_progress = active != 0; }
