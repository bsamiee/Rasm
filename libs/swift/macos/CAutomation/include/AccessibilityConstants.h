#pragma once

// --- [CONSTANTS] -----------------------------------------------------------------------

#define CA_AX_CONSTANTS(X) \
    X(NSAccessibilityAttributeName, value_increment_attribute, valueIncrement, kAXValueIncrementAttribute) \
    X(NSAccessibilityAttributeName, selected_text_marker_range_attribute, selectedTextMarkerRange, kAXSelectedTextMarkerRangeAttribute) \
    X(NSAccessibilityAttributeName, aria_current_attribute, ariaCurrent, kAXARIACurrentAttribute) \
    X(NSAccessibilityAttributeName, aria_row_count_attribute, ariaRowCount, kAXARIARowCountAttribute) \
    X(NSAccessibilityAttributeName, dom_identifier_attribute, domIdentifier, kAXDOMIdentifierAttribute) \
    X(NSAccessibilityAttributeName, invalid_attribute, invalid, kAXInvalidAttribute) \
    X(NSAccessibilityAttributeName, loaded_attribute, loaded, kAXLoadedAttribute) \
    X(NSAccessibilityAttributeName, loading_progress_attribute, loadingProgress, kAXLoadingProgressAttribute) \
    X(NSAccessibilityAttributeName, menu_item_cmd_char_attribute, menuItemCmdChar, kAXMenuItemCmdCharAttribute) \
    X(NSAccessibilityAttributeName, menu_item_cmd_glyph_attribute, menuItemCmdGlyph, kAXMenuItemCmdGlyphAttribute) \
    X(NSAccessibilityAttributeName, menu_item_cmd_modifiers_attribute, menuItemCmdModifiers, kAXMenuItemCmdModifiersAttribute) \
    X(NSAccessibilityAttributeName, menu_item_cmd_virtual_key_attribute, menuItemCmdVirtualKey, kAXMenuItemCmdVirtualKeyAttribute) \
    X(NSAccessibilityAttributeName, menu_item_mark_char_attribute, menuItemMarkChar, kAXMenuItemMarkCharAttribute) \
    X(NSAccessibilityAttributeName, menu_item_primary_ui_element_attribute, menuItemPrimaryUIElement, kAXMenuItemPrimaryUIElementAttribute) \
    X(NSAccessibilityAttributeName, value_wraps_attribute, valueWraps, kAXValueWrapsAttribute) \
    X(NSAccessibilityAttributeName, manual_accessibility_attribute, manualAccessibility, CFSTR("AXManualAccessibility")) \
    X(NSAccessibilityRole, date_field_role, dateField, kAXDateFieldRole) \
    X(NSAccessibilityRole, time_field_role, timeField, kAXTimeFieldRole) \
    X(NSAccessibilitySubrole, application_alert_dialog_subrole, applicationAlertDialog, kAXApplicationAlertDialogSubrole) \
    X(NSAccessibilitySubrole, application_dialog_subrole, applicationDialog, kAXApplicationDialogSubrole) \
    X(NSAccessibilityNotificationName, menu_opened_notification, menuOpened, kAXMenuOpenedNotification) \
    X(NSAccessibilityNotificationName, menu_closed_notification, menuClosed, kAXMenuClosedNotification) \
    X(NSAccessibilityNotificationName, menu_item_selected_notification, menuItemSelected, kAXMenuItemSelectedNotification) \
    X(NSAccessibilityNotificationName, element_busy_changed_notification, elementBusyChanged, kAXElementBusyChangedNotification) \
    X(NSAccessibilityNotificationName, layout_complete_notification, layoutComplete, kAXLayoutCompleteNotification) \
    X(NSAccessibilityNotificationName, load_complete_notification, loadComplete, kAXLoadCompleteNotification) \
    X(NSAccessibilityParameterizedAttributeName, text_marker_range_for_ui_element_parameterized_attribute, textMarkerRangeForUIElement, kAXTextMarkerRangeForUIElementParameterizedAttribute) \
    X(NSAccessibilityParameterizedAttributeName, index_for_text_marker_parameterized_attribute, indexForTextMarker, kAXIndexForTextMarkerParameterizedAttribute) \
    X(NSAccessibilityParameterizedAttributeName, text_marker_for_index_parameterized_attribute, textMarkerForIndex, kAXTextMarkerForIndexParameterizedAttribute) \
    X(NSAccessibilityParameterizedAttributeName, select_text_with_criteria_parameterized_attribute, selectTextWithCriteria, CFSTR("AXSelectTextWithCriteria"))
