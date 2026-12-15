#include "accessibility.h"

#import <Foundation/NSDictionary.h>
#import <Foundation/NSString.h>
#import <Foundation/NSValue.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

bool ax_is_process_trusted(CFStringRef bundle_identifier, bool prompt) {
    NSString* const key = (__bridge NSString*)kAXTrustedCheckOptionPrompt;
#ifdef __MAC_27_3
    if (@available(macOS 27.3, *)) {
        NSString* const target = (__bridge NSString*)(bundle_identifier != nil ? bundle_identifier : kAXTrustedCheckTargetAllApplications);
        return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{key : @(prompt), (__bridge NSString*)kAXTrustedCheckOptionTargetBundleIdentifier : target}) != 0U;
    }
#else
    (void)bundle_identifier;
#endif
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{key : @(prompt)}) != 0U;
}
