#pragma once

#include <ApplicationServices/ApplicationServices.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [CONSTANTS] -----------------------------------------------------------------------

#define kAXAttributedDescriptionAttribute CFSTR("AXAttributedDescription")
#define kAXChromeAXNodeIdAttribute CFSTR("ChromeAXNodeId")
#define kAXLanguageAttribute CFSTR("AXLanguage")
#define kAXManualAccessibilityAttribute CFSTR("AXManualAccessibility")
#define kAXSelectTextWithCriteriaParameterizedAttribute CFSTR("AXSelectTextWithCriteria")
#define kAXSelectTextActivity CFSTR("AXSelectTextActivity")
#define kAXSelectTextActivityFindAndReplace CFSTR("AXSelectTextActivityFindAndReplace")
#define kAXSelectTextReplacementString CFSTR("AXSelectTextReplacementString")
#define kAXSelectTextSearchStrings CFSTR("AXSelectTextSearchStrings")
#define kAXVisibleOnlyKey CFSTR("AXVisibleOnly")

static const AXMenuItemModifiers rasm_spi_menu_item_modifier_function CF_SWIFT_NAME(functionModifier) = (AXMenuItemModifiers)(1U << 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELEMENTS]

AXError _AXUIElementGetActualPid(AXUIElementRef element, pid_t* process);
AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID* window);

// --- [CURSORS]

CGError CoreCursorGetDataSize(int connection, int cursor, int* length);
CGError CoreCursorGetData(int connection,
                          int cursor,
                          void* _Nullable data,
                          int* length,
                          int* _Nullable row_bytes,
                          CGSize* size,
                          CGPoint* _Nullable hot_spot,
                          int* _Nullable depth,
                          int* _Nullable components,
                          int* _Nullable bits,
                          int* frames,
                          int* duration);

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
