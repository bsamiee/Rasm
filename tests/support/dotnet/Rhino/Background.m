#import <AppKit/AppKit.h>
#import <objc/runtime.h>

// --- [CONSTANTS] -----------------------------------------------------------------------

static IMP standard_user_defaults;
static IMP order_window;
static IMP set_activation_policy;
static IMP document_class_for_type;
static IMP set_is_visible;
static IMP run_modal_session;
static _Thread_local BOOL license_progress;

// --- [OPERATIONS] ----------------------------------------------------------------------

static CFStringRef preferences_domain(void) {
    static CFStringRef domain;
    const char* path = getenv("RASM_RHINO_PREFERENCES");
    if (domain == NULL && path != NULL) {
        domain = CFStringCreateWithCString(kCFAllocatorDefault, path, kCFStringEncodingUTF8);
    }
    return domain;
}

static CFStringRef redirected(CFStringRef app) {
    return preferences_domain() != NULL
                   && (app == kCFPreferencesCurrentApplication
                       || (app != NULL && (CFEqual(app, (__bridge CFStringRef)NSProcessInfo.processInfo.processName) || CFStringHasPrefix(app, CFSTR("com.mcneel.rhinoceros")))))
               ? preferences_domain()
               : app;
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

static OSStatus untransformed(const ProcessSerialNumber* process, ProcessApplicationTransformState state) {
    if (state == kProcessTransformToBackgroundApplication) {
        return TransformProcessType(process, state);
    }
    fprintf(stderr, "[background] refused TransformProcessType(%u)\n", (unsigned)state);
    return noErr;
}

__attribute__((used, section("__DATA,__interpose"))) static struct {
    const void* replacement;
    const void* original;
} Interposed[] = {
    {(const void*)copy_app_value, (const void*)CFPreferencesCopyAppValue},
    {(const void*)set_app_value, (const void*)CFPreferencesSetAppValue},
    {(const void*)app_synchronize, (const void*)CFPreferencesAppSynchronize},
    {(const void*)get_app_boolean_value, (const void*)CFPreferencesGetAppBooleanValue},
    {(const void*)get_app_integer_value, (const void*)CFPreferencesGetAppIntegerValue},
    {(const void*)copy_value, (const void*)CFPreferencesCopyValue},
    {(const void*)set_value, (const void*)CFPreferencesSetValue},
    {(const void*)synchronize, (const void*)CFPreferencesSynchronize},
    {(const void*)copy_key_list, (const void*)CFPreferencesCopyKeyList},
    {(const void*)untransformed, (const void*)TransformProcessType},
};

static NSUserDefaults* standard(id self, SEL _cmd) {
    CFStringRef domain = preferences_domain();
    if (domain == NULL) {
        return ((NSUserDefaults * (*)(id, SEL)) standard_user_defaults)(self, _cmd);
    }
    static NSUserDefaults* defaults;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        defaults = [[NSUserDefaults alloc] initWithSuiteName:(__bridge NSString*)domain];
    });
    return defaults;
}

static void alert(NSString* line) {
    fprintf(stderr, "[background] %s\n", line.UTF8String);
    const char* path = getenv("RASM_RHINO_ALERTS");
    FILE* file = path == NULL ? NULL : fopen(path, "a");
    if (file == NULL) {
        return;
    }
    fprintf(file, "%s\n", [line stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String);
    fclose(file);
}

static NSString* texts_of(NSView* view) {
    NSMutableArray<NSString*>* texts = [NSMutableArray array];
    if ([view isKindOfClass:[NSTextField class]] && ((NSTextField*)view).stringValue.length > 0) {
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

static BOOL is_document_window(NSWindow* window) {
    const char* name = object_getClassName(window);
    return strncmp(name, "MRDocument", 10) == 0;
}

static void order_offscreen(NSWindow* self) {
    self.alphaValue = 0.0;
    self.ignoresMouseEvents = YES;
    [self setFrameOrigin:NSMakePoint(-100000.0, -100000.0)];
    ((void (*)(id, SEL, NSWindowOrderingMode, NSInteger))order_window)(self, @selector(orderWindow:relativeTo:), NSWindowBelow, 0);
}

static void unordered(NSWindow* self, SEL _cmd, NSWindowOrderingMode place, NSInteger relativeTo) {
    if (place == NSWindowOut) {
        ((void (*)(id, SEL, NSWindowOrderingMode, NSInteger))order_window)(self, _cmd, place, relativeTo);
    } else if (is_document_window(self)) {
        order_offscreen(self);
    }
}

static void unshown(NSWindow* self, SEL _cmd, ...) {
    if (is_document_window(self)) {
        order_offscreen(self);
    }
}

static void invisible(NSWindow* self, SEL _cmd, BOOL visible) {
    if (!visible) {
        ((void (*)(id, SEL, BOOL))set_is_visible)(self, _cmd, visible);
    } else if (is_document_window(self)) {
        order_offscreen(self);
    }
}

static BOOL prohibited(NSApplication* self, SEL _cmd, NSApplicationActivationPolicy policy) {
    return ((BOOL (*)(id, SEL, NSApplicationActivationPolicy))set_activation_policy)(self, _cmd, NSApplicationActivationPolicyProhibited);
}

static void inactive(id self, SEL _cmd, ...) {}

static BOOL unactivated(NSRunningApplication* self, SEL _cmd, NSApplicationActivationOptions options) { return NO; }

static NSModalResponse refused_alert(NSAlert* self, SEL _cmd) {
    alert([NSString stringWithFormat:@"alert refused: %@ | %@", self.messageText, self.informativeText]);
    return NSModalResponseAbort;
}

static NSModalResponse refused_modal(id self, SEL _cmd, NSWindow* window) {
    alert([NSString stringWithFormat:@"modal window refused: %s '%@' %@", object_getClassName(window), window.title, texts_of(window.contentView)]);
    return NSModalResponseAbort;
}

static void unshown_session(NSApplication* self, SEL _cmd, NSWindow* window, NSWindow* relative) {
    if (!license_progress) {
        alert([NSString stringWithFormat:@"modal session refused: %s '%@' %@", object_getClassName(window), window.title, texts_of(window.contentView)]);
    }
}

static NSModalResponse restricted_session(NSApplication* self, SEL _cmd, NSModalSession session) {
    return license_progress ? ((NSModalResponse (*)(id, SEL, NSModalSession))run_modal_session)(self, _cmd, session) : NSModalResponseAbort;
}

static Class document_class(NSDocumentController* self, SEL _cmd, NSString* type) {
    static NSDictionary<NSString*, NSString*>* classes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURL* app = [[NSBundle bundleForClass:NSClassFromString(@"MRDocument")].bundleURL URLByDeletingLastPathComponent].URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
        NSMutableDictionary* table = [NSMutableDictionary dictionary];
        for (NSDictionary* row in [NSBundle bundleWithURL:app].infoDictionary[@"CFBundleDocumentTypes"]) {
            if (row[@"NSDocumentClass"] != nil) {
                table[row[@"CFBundleTypeName"]] = row[@"NSDocumentClass"];
            }
        }
        classes = table;
    });
    return NSClassFromString(classes[type]) ?: ((Class (*)(id, SEL, NSString*))document_class_for_type)(self, _cmd, type);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

__attribute__((constructor)) static void background(void) {
    standard_user_defaults = method_setImplementation(class_getClassMethod([NSUserDefaults class], @selector(standardUserDefaults)), (IMP)standard);
    order_window = method_setImplementation(class_getInstanceMethod([NSWindow class], @selector(orderWindow:relativeTo:)), (IMP)unordered);
    method_setImplementation(class_getInstanceMethod([NSWindow class], @selector(orderFrontRegardless)), (IMP)unshown);
    method_setImplementation(class_getInstanceMethod([NSWindow class], @selector(makeKeyAndOrderFront:)), (IMP)unshown);
    set_is_visible = method_setImplementation(class_getInstanceMethod([NSWindow class], @selector(setIsVisible:)), (IMP)invisible);
    set_activation_policy = method_setImplementation(class_getInstanceMethod([NSApplication class], @selector(setActivationPolicy:)), (IMP)prohibited);
    for (NSString* name in @[ @"activateIgnoringOtherApps:", @"activate", @"unhide:", @"unhideWithoutActivation" ]) {
        method_setImplementation(class_getInstanceMethod([NSApplication class], NSSelectorFromString(name)), (IMP)inactive);
    }
    method_setImplementation(class_getInstanceMethod([NSRunningApplication class], @selector(activateWithOptions:)), (IMP)unactivated);
    method_setImplementation(class_getInstanceMethod([NSAlert class], @selector(runModal)), (IMP)refused_alert);
    method_setImplementation(class_getInstanceMethod([NSApplication class], @selector(runModalForWindow:)), (IMP)refused_modal);
    method_setImplementation(class_getInstanceMethod([NSApplication class], NSSelectorFromString(@"_orderFrontModalWindow:relativeToWindow:")), (IMP)unshown_session);
    run_modal_session = method_setImplementation(class_getInstanceMethod([NSApplication class], @selector(runModalSession:)), (IMP)restricted_session);
    document_class_for_type = method_setImplementation(class_getInstanceMethod([NSDocumentController class], @selector(documentClassForType:)), (IMP)document_class);
}

// --- [EXPORTS] -------------------------------------------------------------------------

void rasm_background_set_license_progress(int active) { license_progress = active != 0; }
