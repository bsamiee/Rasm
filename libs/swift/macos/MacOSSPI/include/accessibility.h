#pragma once

#include <stdint.h>

#include <ApplicationServices/ApplicationServices.h> // IWYU pragma: export
#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFData.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFString.h>
#include <CoreGraphics/CGWindow.h>
#include <os/base.h>
#include <sys/types.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __swift__
enum AXMenuItemModifiers : UInt32;
#endif

static const AXMenuItemModifiers kAXMenuItemModifierFunction CF_SWIFT_NAME(AXMenuItemModifiers.function) = (AXMenuItemModifiers)(1U << 4U);

// --- [ATTRIBUTES]

#define kAXAttributedDescriptionAttribute CFSTR("AXAttributedDescription")
#define kAXAttributedUserInputLabelsAttribute CFSTR("AXAttributedUserInputLabels")
#define kAXClassNameAttribute CFSTR("AXClassName")
#define kAXContentSizeAttribute CFSTR("AXContentSize")
#define kAXEnhancedUserInterfaceAttribute CFSTR("AXEnhancedUserInterface")
#define kAXFrameAttribute CFSTR("AXFrame")
#define kAXFullScreenAttribute CFSTR("AXFullScreen")
#define kAXManualAccessibilityAttribute CFSTR("AXManualAccessibility")
#define kAXPreferredLanguageAttribute CFSTR("AXPreferredLanguage")
#define kAXSectionsAttribute CFSTR("AXSections")
#define kAXSupportsEventProcessedNotificationAttribute CFSTR("AXSupportsEventProcessedAttribute")
#define kAXSupportsMainThreadIdleNotificationAttribute CFSTR("AXSupportsMainThreadIdleNotification")
#define kAXUserInputLabelsAttribute CFSTR("AXUserInputLabels")

// --- [PARAMETERIZED_ATTRIBUTES]

#define kAXRangesForSearchPredicateParameterizedAttribute CFSTR("AXRangesForSearchPredicate")
#define kAXScrollToShowDescendantParameterizedAttributeAction CFSTR("AXScrollToShowDescendant")
#define kAXSearchTextWithCriteriaParameterizedAttribute CFSTR("AXSearchTextWithCriteria")
#define kAXSelectTextWithCriteriaParameterizedAttribute CFSTR("AXSelectTextWithCriteria")
#define kAXTextOperationParameterizedAttribute CFSTR("AXTextOperation")
#define kAXUIElementCountForSearchPredicateParameterizedAttribute CFSTR("AXUIElementCountForSearchPredicate")

// --- [PARAMETER_KEYS]

#define kAXSearchImmediateDescendantsOnlyKey CFSTR("AXImmediateDescendantsOnly")
#define kAXSearchVisibleOnlyKey CFSTR("AXVisibleOnly")
#define kAXSearchTextSearchStringsKey CFSTR("AXSearchTextSearchStrings")
#define kAXSearchTextStartFromKey CFSTR("AXSearchTextStartFrom")
#define kAXSearchTextDirectionKey CFSTR("AXSearchTextDirection")
#define kAXSelectTextActivityKey CFSTR("AXSelectTextActivity")
#define kAXSelectTextAmbiguityResolutionKey CFSTR("AXSelectTextAmbiguityResolution")
#define kAXSelectTextReplacementStringKey CFSTR("AXSelectTextReplacementString")
#define kAXSelectTextSearchStringsKey CFSTR("AXSelectTextSearchStrings")
#define kAXTextOperationMarkerRangesKey CFSTR("AXTextOperationMarkerRanges")
#define kAXTextOperationTypeKey CFSTR("AXTextOperationType")
#define kAXTextOperationIndividualReplacementStringsKey CFSTR("AXTextOperationIndividualReplacementStrings")
#define kAXTextOperationReplacementStringKey CFSTR("AXTextOperationReplacementString")
#define kAXTextOperationSmartReplaceKey CFSTR("AXTextOperationSmartReplace")

// --- [TEXT_SEARCH]

#define kAXSearchTextStartFromBegin CFSTR("AXSearchTextStartFromBegin")
#define kAXSearchTextStartFromEnd CFSTR("AXSearchTextStartFromEnd")
#define kAXSearchTextDirectionBackward CFSTR("AXSearchTextDirectionBackward")
#define kAXSearchTextDirectionClosest CFSTR("AXSearchTextDirectionClosest")
#define kAXSearchTextDirectionAll CFSTR("AXSearchTextDirectionAll")

// --- [SELECTION]

#define kAXSelectTextActivityFindAndReplace CFSTR("AXSelectTextActivityFindAndReplace")
#define kAXSelectTextActivityFindAndCapitalize CFSTR("AXSelectTextActivityFindAndCapitalize")
#define kAXSelectTextActivityFindAndLowercase CFSTR("AXSelectTextActivityFindAndLowercase")
#define kAXSelectTextActivityFindAndUppercase CFSTR("AXSelectTextActivityFindAndUppercase")
#define kAXSelectTextAmbiguityResolutionClosestAfterSelection CFSTR("AXSelectTextAmbiguityResolutionClosestAfterSelection")
#define kAXSelectTextAmbiguityResolutionClosestBeforeSelection CFSTR("AXSelectTextAmbiguityResolutionClosestBeforeSelection")

// --- [TEXT_OPERATIONS]

#define kAXTextOperationTypeReplace CFSTR("TextOperationReplace")
#define kAXTextOperationTypeReplacePreserveCase CFSTR("TextOperationReplacePreserveCase")
#define kAXTextOperationTypeCapitalize CFSTR("Capitalize")
#define kAXTextOperationTypeLowercase CFSTR("Lowercase")
#define kAXTextOperationTypeUppercase CFSTR("Uppercase")

// --- [SECTION_KEYS]

#define kAXSectionDescriptionKey CFSTR("SectionDescription")
#define kAXSectionObjectKey CFSTR("SectionObject")
#define kAXSectionUniqueIDKey CFSTR("SectionUniqueID")

// --- [NOTIFICATIONS]

#define kAXEventProcessedNotification CFSTR("AXEventProcessed")
#define kAXFocusedTabChangedNotification CFSTR("AXFocusedTabChanged")
#define kAXMainThreadIdleNotification CFSTR("AXMainThreadIdle")
#define kAXRemoteApplicationElementsAddedNotification CFSTR("AXRemoteApplicationElementsAdded")
#define kAXRemoteApplicationElementsRemovedNotification CFSTR("AXRemoteApplicationElementsRemoved")

// --- [NOTIFICATION_KEYS]

#define kAXEventSourceProcessIDKey CFSTR("AXEventSourceProcessIDKey")
#define kAXEventSourceStateIDKey CFSTR("AXEventSourceStateID")
#define kAXEventSourceUserDataKey CFSTR("AXEventSourceUserDataKey")
#define kAXEventTimestampKey CFSTR("AXEventTimestampKey")
#define kAXMainThreadIdleUntilKey CFSTR("AXMainThreadIdleUntilKey")
#define kAXRemoteApplicationElementsKey CFSTR("AXRemoteApplicationElementsKey")

// --- [SUBROLES]

#define kAXSegmentSubrole CFSTR("AXSegment")

// --- [HIERARCHY_KEYS]

#define AX_HIERARCHY_KEYS(X, SEP) \
    X(ArrayAttributes) SEP X(SkipInspectionForAttributes) \
    SEP X(MaxArrayCount) \
    SEP X(MaxDepth) \
    SEP X(ReturnAttributeErrors) \
    SEP X(TruncateStrings) \
    SEP X(IncompleteResult) \
    SEP X(ResultCount) \
    SEP X(ResultError) \
    SEP X(ResultValue)

#define AX_HIERARCHY_KEY(name) extern OS_WEAK_IMPORT const CFStringRef _Nullable kAXUIElementCopyHierarchy##name##Key;
AX_HIERARCHY_KEYS(AX_HIERARCHY_KEY, )
#undef AX_HIERARCHY_KEY

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __swift__
typedef const struct CF_BRIDGED_TYPE(id) __AXUIElement* AXUIElementRef;
#endif

struct ax_remote_token {
    pid_t process;
    uint32_t reserved;
    uint32_t signature;
    uint32_t element_low;
    uint32_t element_high;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELEMENTS]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(AXUIElement.createWithRemoteToken(process:element:)) static inline CF_RETURNS_RETAINED AXUIElementRef
    _Nullable ax_ui_element_create_with_remote_token(pid_t process, uint64_t element) {
    extern OS_WEAK_IMPORT OS_NOTHROW CF_RETURNS_RETAINED AXUIElementRef _Nullable ax_ui_element_create_with_remote_token_symbol(CFDataRef token) __asm__("__AXUIElementCreateWithRemoteToken");
    const struct ax_remote_token token_fields = {.process = process, .reserved = 0, .signature = 0x636F636FU, .element_low = (uint32_t)element, .element_high = (uint32_t)(element >> 32U)};
    const bool available = &ax_ui_element_create_with_remote_token_symbol != nullptr;
    const CFDataRef _Nullable token = available ? CFDataCreate(kCFAllocatorDefault, (const uint8_t*)&token_fields, sizeof(token_fields)) : nullptr;
    const AXUIElementRef _Nullable remote = token != nullptr ? ax_ui_element_create_with_remote_token_symbol(token) : nullptr;
    token != nullptr ? CFRelease(token) : (void)0;
    return remote;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(AXUIElement.getActualPid(self:_:)) static inline AXError ax_ui_element_get_actual_pid(AXUIElementRef element, pid_t* CF_NOESCAPE pid) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(ax_ui_element_get_actual_pid) ax_actual_pid __asm__("__AXUIElementGetActualPid");
    return &ax_actual_pid != nullptr ? ax_actual_pid(element, pid) : kAXErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(AXUIElement.getWindow(self:_:)) static inline AXError ax_ui_element_get_window(AXUIElementRef element, CGWindowID* CF_NOESCAPE window) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(ax_ui_element_get_window) ax_window __asm__("__AXUIElementGetWindow");
    return &ax_window != nullptr ? ax_window(element, window) : kAXErrorNotImplemented;
}

// --- [HIERARCHY]

extern OS_WEAK_IMPORT OS_NOTHROW AXError AXUIElementCopyHierarchy(
    AXUIElementRef element, CFArrayRef attributes, CFDictionaryRef _Nullable options, CFTypeRef _Nullable CF_RETURNS_RETAINED* _Nonnull CF_NOESCAPE result) CF_REFINED_FOR_SWIFT;

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(AXUIElement.canCopyHierarchy()) static inline bool ax_ui_element_can_copy_hierarchy(void) {
#define AX_HIERARCHY_KEY_PRESENT(name) (&kAXUIElementCopyHierarchy##name##Key != nullptr && kAXUIElementCopyHierarchy##name##Key != nullptr)
    return &AXUIElementCopyHierarchy != nullptr && AX_HIERARCHY_KEYS(AX_HIERARCHY_KEY_PRESENT, &&);
#undef AX_HIERARCHY_KEY_PRESENT
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(AXUIElement.copyHierarchy(self:_:options:_:)) static inline AXError
    ax_ui_element_copy_hierarchy(AXUIElementRef element, CFArrayRef attributes, CFDictionaryRef _Nullable options, CFTypeRef _Nullable CF_RETURNS_RETAINED* _Nonnull CF_NOESCAPE result) {
    *result = nullptr;
    return ax_ui_element_can_copy_hierarchy() ? AXUIElementCopyHierarchy(element, attributes, options, result) : kAXErrorNotImplemented;
}

#undef AX_HIERARCHY_KEYS

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
