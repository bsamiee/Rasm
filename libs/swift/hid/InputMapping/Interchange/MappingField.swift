internal import Encoding

// --- [DOCUMENT FIELDS] -----------------------------------------------------------------

enum MappingField: String, Sendable {
    case accessibilityMonitoring = "accessibility_monitoring"
    case additionalDeviceIdentifierFields = "additional_device_identifier_fields"
    case simultaneousWindow = "basic.simultaneous_threshold_milliseconds"
    case delay = "basic.to_delayed_action_delay_milliseconds"
    case aloneTimeout = "basic.to_if_alone_timeout_milliseconds"
    case heldThreshold = "basic.to_if_held_down_threshold_milliseconds"
    case bundleIdentifier = "bundle_identifier"
    case bundleIdentifiers = "bundle_identifiers"
    case button
    case buttons
    case checkForUpdates = "check_for_updates"
    case updateOnStartup = "check_for_updates_on_startup"
    case complexModifications = "complex_modifications"
    case conditions
    case connectedDeviceCapabilities = "connected_device_capabilities"
    case controlID = "control_id"
    case cooldown = "cooldown_milliseconds"
    case delayMilliseconds = "delay_milliseconds"
    case openDelay = "delay_milliseconds_before_open_device"
    case sleepDelay = "delay_milliseconds_before_sleep_shortcut"
    case description
    case descriptionNotes = "description_notes"
    case allowsInterruption = "detect_key_down_uninterruptedly"
    case deviceAddress = "device_address"
    case deviceID = "device_id"
    case deviceDetails = "device_identifier_values_for_ui"
    case deviceIdentifiers = "device_identifiers"
    case devices
    case directionLockThreshold = "direction_lock_threshold"
    case discard
    case disableBuiltInKeyboardIfExists = "disable_built_in_keyboard_if_exists"
    case divertableControlIDs = "divertable_control_ids"
    case down
    case duration = "duration_milliseconds"
    case eventTapFallback = "enable_cgeventtap_fallback"
    case multitouch = "enable_multitouch_extension"
    case enableNotificationWindow = "enable_notification_window"
    case enabled
    case endpoint
    case evalJS = "eval_js"
    case expression
    case externalEditorPath = "external_editor_path"
    case fallbackTo = "fallback_to"
    case filePath = "file_path"
    case filePaths = "file_paths"
    case filtersDeviceEvents = "filter_useless_events_from_specific_devices"
    case flip
    case fnFunctionKeys = "fn_function_keys"
    case focusedElement = "focused_ui_element"
    case focusedWindow = "focused_window"
    case from
    case frontmostApplication = "frontmost_application"
    case excludedBundles = "frontmost_application_history_exclusion_bundle_identifiers"
    case excludedPaths = "frontmost_application_history_exclusion_file_paths"
    case historyIndex = "frontmost_application_history_index"
    case gamePadSwapSticks = "game_pad_swap_sticks"
    case global
    case halt
    case held = "held_down_milliseconds"
    case hold = "hold_down_milliseconds"
    case horizontalWheel = "horizontal_wheel"
    case id
    case identifiers
    case ignore
    case ignoresPointers = "ignore_pointing_device_events_by_default"
    case ignoreVendorEvents = "ignore_vendor_events"
    case showsStickyModifiers = "indicate_sticky_modifier_keys_state"
    case inputModeID = "input_mode_id"
    case inputSourceID = "input_source_id"
    case inputSources = "input_sources"
    case integerValue = "integer_value"
    case isApple = "is_apple"
    case isBuiltInKeyboard = "is_built_in_keyboard"
    case isBuiltInPointingDevice = "is_built_in_pointing_device"
    case isBuiltInTouchBar = "is_built_in_touch_bar"
    case isConsumer = "is_consumer"
    case isGamePad = "is_game_pad"
    case isKeyboard = "is_keyboard"
    case isPointingDevice = "is_pointing_device"
    case isTouchBar = "is_touch_bar"
    case isVirtualDevice = "is_virtual_device"
    case keyDownOrder = "key_down_order"
    case keyUpExpression = "key_up_expression"
    case keyUpOrder = "key_up_order"
    case keyUpValue = "key_up_value"
    case keyUpWhen = "key_up_when"
    case layout = "keyboard_type_v2"
    case keyboardTypes = "keyboard_types"
    case language
    case lazy
    case left
    case locationID = "location_id"
    case hidpp = "logitech_hidpp"
    case machineIdentifier = "karabiner_machine_identifier"
    case machineSpecific = "machine_specific"
    case maintainers
    case mandatory
    case manipulateCapsLockLED = "manipulate_caps_lock_led"
    case manipulators
    case manufacturer
    case modifiers
    case momentumScrollEnabled = "momentum_scroll_enabled"
    case mouseKeyScale = "mouse_key_xy_scale"
    case scrollSpeed = "mouse_motion_to_scroll.speed"
    case name
    case notificationWindowFontSize = "notification_window_font_size"
    case notificationWindowPosition = "notification_window_position"
    case respectsVisibleFrame = "notification_window_respect_screen_visible_frame"
    case notificationWindowShowIcon = "notification_window_show_icon"
    case optional
    case options
    case otherKeys = "other_keys"
    case parameters
    case payload
    case wheelScale = "pointing_motion_wheels_multiplier"
    case motionScale = "pointing_motion_xy_multiplier"
    case product
    case productID = "product_id"
    case profiles
    case recentDuration = "recent_time_duration_milliseconds"
    case relativeTo = "relative_to"
    case prioritizesModifiers = "reorder_same_timestamp_input_events_to_prioritize_modifiers"
    case repetition = "repeat"
    case right
    case rules
    case sampling = "sampling_interval_milliseconds"
    case screen
    case scrollInterval = "scroll_event_interval_milliseconds_threshold"
    case selected
    case serialNumber = "serial_number"
    case showAdditionalMenuItems = "show_additional_menu_items"
    case showInMenuBar = "show_in_menu_bar"
    case showProfileNameInMenuBar = "show_profile_name_in_menu_bar"
    case showQuitConfirmationMenu = "show_quit_confirmation_menu"
    case simpleModifications = "simple_modifications"
    case simultaneousOptions = "simultaneous_options"
    case source
    case speedMultiplier = "speed_multiplier"
    case swapsISOKeys = "swap_grave_accent_and_non_us_backslash"
    case swap
    case text
    case threshold
    case title
    case to
    case toAfterKeyUp = "to_after_key_up"
    case toDelayedAction = "to_delayed_action"
    case toIfAlone = "to_if_alone"
    case toIfCanceled = "to_if_canceled"
    case toIfHeldDown = "to_if_held_down"
    case toIfInvoked = "to_if_invoked"
    case toIfOtherKeyPressed = "to_if_other_key_pressed"
    case transport
    case treatAsBuiltInKeyboard = "treat_as_built_in_keyboard"
    case type
    case languagePreference = "ui_language"
    case unsafeUI = "unsafe_ui"
    case up
    case value
    case vendorID = "vendor_id"
    case verticalWheel = "vertical_wheel"
    case virtualKeyboard = "virtual_hid_keyboard"
    case x
    case y
}

extension JSONValue {
    static func mapping(_ fields: [MappingField: JSONValue]) -> Self { .object(Dictionary(uniqueKeysWithValues: fields.map { ($0.key.rawValue, $0.value) })) }

    subscript(_ field: MappingField) -> Self? { self[field.rawValue] }
}

extension Dictionary where Key == String, Value == JSONValue {
    subscript(_ field: MappingField) -> JSONValue? {
        get { self[field.rawValue] }
        set { self[field.rawValue] = newValue }
    }
}
