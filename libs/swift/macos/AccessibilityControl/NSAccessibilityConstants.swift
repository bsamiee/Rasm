public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import MacOSSPI

// --- [ATTRIBUTES] ----------------------------------------------------------------------

extension NSAccessibility.Attribute {
    public static let ariaCurrent = Self(rawValue: kAXARIACurrentAttribute)
    public static let ariaPosInSet = Self(rawValue: kAXARIAPosInSetAttribute)
    public static let ariaRowCount = Self(rawValue: kAXARIARowCountAttribute)
    public static let ariaSetSize = Self(rawValue: kAXARIASetSizeAttribute)
    public static let attributedDescription = Self(rawValue: kAXAttributedDescriptionAttribute)
    public static let attributedUserInputLabels = Self(rawValue: kAXAttributedUserInputLabelsAttribute)
    public static let contentSize = Self(rawValue: kAXContentSizeAttribute)
    public static let domIdentifier = Self(rawValue: kAXDOMIdentifierAttribute)
    public static let editableAncestor = Self(rawValue: kAXEditableAncestorAttribute)
    public static let endTextMarker = Self(rawValue: kAXEndTextMarkerAttribute)
    public static let enhancedUserInterface = Self(rawValue: kAXEnhancedUserInterfaceAttribute)
    public static let frame = Self(rawValue: kAXFrameAttribute)
    public static let fullScreen = Self(rawValue: kAXFullScreenAttribute)
    public static let hasPopup = Self(rawValue: kAXHasPopupAttribute)
    public static let intersectionWithSelectionRange = Self(rawValue: kAXIntersectionWithSelectionRangeAttribute)
    public static let invalid = Self(rawValue: kAXInvalidAttribute)
    public static let loaded = Self(rawValue: kAXLoadedAttribute)
    public static let loadingProgress = Self(rawValue: kAXLoadingProgressAttribute)
    public static let manualAccessibility = Self(rawValue: kAXManualAccessibilityAttribute)
    public static let markedTextMarkerRange = Self(rawValue: kAXTextInputMarkedTextMarkerRangeAttribute)
    public static let menuItemCmdChar = Self(rawValue: kAXMenuItemCmdCharAttribute)
    public static let menuItemCmdGlyph = Self(rawValue: kAXMenuItemCmdGlyphAttribute)
    public static let menuItemCmdModifiers = Self(rawValue: kAXMenuItemCmdModifiersAttribute)
    public static let menuItemCmdVirtualKey = Self(rawValue: kAXMenuItemCmdVirtualKeyAttribute)
    public static let menuItemMarkChar = Self(rawValue: kAXMenuItemMarkCharAttribute)
    public static let menuItemPrimaryUIElement = Self(rawValue: kAXMenuItemPrimaryUIElementAttribute)
    public static let popupValue = Self(rawValue: kAXPopupValueAttribute)
    public static let preferredLanguage = Self(rawValue: kAXPreferredLanguageAttribute)
    public static let sections = Self(rawValue: kAXSectionsAttribute)
    public static let selectedTextMarkerRange = Self(rawValue: kAXSelectedTextMarkerRangeAttribute)
    public static let startTextMarker = Self(rawValue: kAXStartTextMarkerAttribute)
    public static let supportsEventProcessedNotification = Self(rawValue: kAXSupportsEventProcessedNotificationAttribute)
    public static let supportsMainThreadIdleNotification = Self(rawValue: kAXSupportsMainThreadIdleNotificationAttribute)
    public static let userInputLabels = Self(rawValue: kAXUserInputLabelsAttribute)
    public static let valueIncrement = Self(rawValue: kAXValueIncrementAttribute)
    public static let valueWraps = Self(rawValue: kAXValueWrapsAttribute)
}

extension NSAccessibility.ParameterizedAttribute {
    static let attributedStringForTextMarkerRange = Self(rawValue: kAXAttributedStringForTextMarkerRangeParameterizedAttribute)
    static let boundsForTextMarkerRange = Self(rawValue: kAXBoundsForTextMarkerRangeParameterizedAttribute)
    static let indexForTextMarker = Self(rawValue: kAXIndexForTextMarkerParameterizedAttribute)
    static let lengthForTextMarkerRange = Self(rawValue: kAXLengthForTextMarkerRangeParameterizedAttribute)
    static let lineForTextMarker = Self(rawValue: kAXLineForTextMarkerParameterizedAttribute)
    static let scrollToShowDescendant = Self(rawValue: kAXScrollToShowDescendantParameterizedAttributeAction)
    static let selectTextWithCriteria = Self(rawValue: kAXSelectTextWithCriteriaParameterizedAttribute)
    static let stringForTextMarkerRange = Self(rawValue: kAXStringForTextMarkerRangeParameterizedAttribute)
    static let textMarkerForIndex = Self(rawValue: kAXTextMarkerForIndexParameterizedAttribute)
    static let textMarkerRangeForLine = Self(rawValue: kAXTextMarkerRangeForLineParameterizedAttribute)
    static let textMarkerRangeForUIElement = Self(rawValue: kAXTextMarkerRangeForUIElementParameterizedAttribute)
}

extension NSAccessibility.Role {
    public static let dateField = Self(rawValue: kAXDateFieldRole)
    public static let dockItem = Self(rawValue: kAXDockItemRole)
    public static let imageMap = Self(rawValue: kAXImageMapRole)
    public static let timeField = Self(rawValue: kAXTimeFieldRole)
}

extension NSAccessibility.Subrole {
    public static let applicationAlertDialog = Self(rawValue: kAXApplicationAlertDialogSubrole)
    public static let applicationDialog = Self(rawValue: kAXApplicationDialogSubrole)
    public static let applicationDockItem = Self(rawValue: kAXApplicationDockItemSubrole)
    public static let dockExtraDockItem = Self(rawValue: kAXDockExtraDockItemSubrole)
    public static let documentDockItem = Self(rawValue: kAXDocumentDockItemSubrole)
    public static let folderDockItem = Self(rawValue: kAXFolderDockItemSubrole)
    public static let minimizedWindowDockItem = Self(rawValue: kAXMinimizedWindowDockItemSubrole)
    public static let processSwitcherList = Self(rawValue: kAXProcessSwitcherListSubrole)
    public static let segment = Self(rawValue: kAXSegmentSubrole)
    public static let separatorDockItem = Self(rawValue: kAXSeparatorDockItemSubrole)
    public static let trashDockItem = Self(rawValue: kAXTrashDockItemSubrole)
    public static let urlDockItem = Self(rawValue: kAXURLDockItemSubrole)
}

// --- [NOTIFICATIONS] ------------------------------------------------------------------

extension NSAccessibility.Notification {
    public static let activeElementChanged = Self(rawValue: kAXActiveElementChangedNotification)
    public static let currentStateChanged = Self(rawValue: kAXCurrentStateChangedNotification)
    public static let elementBusyChanged = Self(rawValue: kAXElementBusyChangedNotification)
    public static let eventProcessed = Self(rawValue: kAXEventProcessedNotification)
    public static let expandedChanged = Self(rawValue: kAXExpandedChangedNotification)
    public static let focusedTabChanged = Self(rawValue: kAXFocusedTabChangedNotification)
    public static let invalidStatusChanged = Self(rawValue: kAXInvalidStatusChangedNotification)
    public static let layoutComplete = Self(rawValue: kAXLayoutCompleteNotification)
    public static let liveRegionChanged = Self(rawValue: kAXLiveRegionChangedNotification)
    public static let liveRegionCreated = Self(rawValue: kAXLiveRegionCreatedNotification)
    public static let loadComplete = Self(rawValue: kAXLoadCompleteNotification)
    public static let mainThreadIdle = Self(rawValue: kAXMainThreadIdleNotification)
    public static let menuClosed = Self(rawValue: kAXMenuClosedNotification)
    public static let menuItemSelected = Self(rawValue: kAXMenuItemSelectedNotification)
    public static let menuOpened = Self(rawValue: kAXMenuOpenedNotification)
    public static let remoteApplicationElementsAdded = Self(rawValue: kAXRemoteApplicationElementsAddedNotification)
    public static let remoteApplicationElementsRemoved = Self(rawValue: kAXRemoteApplicationElementsRemovedNotification)
}

extension NSAccessibility.NotificationUserInfoKey {
    public static let eventSourceProcessID = Self(rawValue: kAXEventSourceProcessIDKey)
    public static let eventSourceStateID = Self(rawValue: kAXEventSourceStateIDKey)
    public static let eventSourceUserData = Self(rawValue: kAXEventSourceUserDataKey)
    public static let eventTimestamp = Self(rawValue: kAXEventTimestampKey)
    public static let mainThreadIdleUntil = Self(rawValue: kAXMainThreadIdleUntilKey)
    public static let remoteApplicationElements = Self(rawValue: kAXRemoteApplicationElementsKey)
    public static let textStateChangeType = Self(rawValue: NSAccessibilitySearchKey.textStateChangeTypeKey.rawValue)
    public static let textStateSync = Self(rawValue: NSAccessibilitySearchKey.textStateSyncKey.rawValue)
    public static let uiElementTitle = Self(rawValue: kAXUIElementTitleKey)
}
