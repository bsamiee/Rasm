#include "accessibility.h"

#import <Foundation/NSDictionary.h>
#import <Foundation/NSString.h>
#import <Foundation/NSValue.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

static bool process_trusted(CFTypeRef _Nullable targets, bool prompt) {
    @autoreleasepool {
#ifdef __MAC_27_3
        if (@available(macOS 27.3, *)) {
            return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{
                (__bridge NSString*)kAXTrustedCheckOptionPrompt : @(prompt),
                (__bridge NSString*)kAXTrustedCheckOptionTargetBundleIdentifier : (__bridge id)(targets != nullptr ? targets : kAXTrustedCheckTargetAllApplications)
            }) != 0U;
        }
#else
        (void)targets;
#endif
        return (prompt ? AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{(__bridge NSString*)kAXTrustedCheckOptionPrompt : @YES}) : AXIsProcessTrusted()) != 0U;
    }
}

bool ax_is_process_trusted(CFStringRef _Nullable bundle_identifier, bool prompt) { return process_trusted(bundle_identifier, prompt); }

#ifdef __MAC_27_3
bool ax_is_process_trusted_for_applications(NSArray<NSString*>* bundle_identifiers, bool prompt) { return process_trusted((__bridge CFArrayRef)bundle_identifiers, prompt); }
#endif
