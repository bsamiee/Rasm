#include "accessibility.h"

#import <Foundation/NSDictionary.h>
#import <Foundation/NSString.h>
#import <Foundation/NSValue.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

static bool process_trusted(id _Nullable targets, bool prompt) {
    @autoreleasepool {
        NSMutableDictionary<NSString*, id>* const options = [NSMutableDictionary dictionaryWithObject:@(prompt) forKey:(__bridge NSString*)kAXTrustedCheckOptionPrompt];
#ifdef __MAC_27_3
        if (@available(macOS 27.3, *)) {
            options[(__bridge NSString*)kAXTrustedCheckOptionTargetBundleIdentifier] = targets != nil ? targets : (__bridge NSString*)kAXTrustedCheckTargetAllApplications;
        }
#else
        (void)targets;
#endif
        return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options) != 0U;
    }
}

bool ax_is_process_trusted(CFStringRef _Nullable bundle_identifier, bool prompt) { return process_trusted((__bridge NSString*)bundle_identifier, prompt); }

#ifdef __MAC_27_3
bool ax_is_process_trusted_for_applications(NSArray<NSString*>* bundle_identifiers, bool prompt) { return process_trusted(bundle_identifiers, prompt); }
#endif
