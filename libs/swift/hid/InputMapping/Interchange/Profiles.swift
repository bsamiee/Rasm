internal import Encoding
internal import Foundation
internal import Keyboard

// --- [SETTINGS] ------------------------------------------------------------------------

extension MappingValue {
    var global: MappingDocument.Global {
        get throws(MappingRefusal) {
            _ = try record()
            let monitor = self[.accessibilityMonitoring]
            _ = try monitor?.record()
            let identifiers = try self[.additionalDeviceIdentifierFields]?.entries().map { item throws(MappingRefusal) in try item.named { MappingDocument.Global.Identity.fields[$0] } } ?? []
            let sleep = try self[.sleepDelay]?.integer(Int.self) ?? 500
            let size = try self[.notificationWindowFontSize]?.integer(Int.self) ?? 13
            let notification = try MappingDocument.Global.Notification(
                visible: self[.enableNotificationWindow]?.boolean ?? true, corner: self[.notificationWindowPosition]?.choice(MappingDocument.Global.Corner.self) ?? .bottomRight,
                respectsVisibleFrame: self[.respectsVisibleFrame]?.boolean ?? true, showsIcon: self[.notificationWindowShowIcon]?.boolean ?? true, fontSize: min(64, max(8, size)))
            return try MappingDocument.Global(
                identifiers: Set(identifiers), observesApplication: monitor?[.frontmostApplication]?.boolean ?? true, observesWindow: monitor?[.focusedWindow]?.boolean ?? true,
                observesElement: monitor?[.focusedElement]?.boolean ?? true, eventTapFallback: self[.eventTapFallback]?.boolean ?? false,
                filtersDeviceEvents: self[.filtersDeviceEvents]?.boolean ?? true, prioritizesModifiers: self[.prioritizesModifiers]?.boolean ?? true,
                sleepDelay: .milliseconds(min(10000, max(0, sleep))), showsMenu: self[.showInMenuBar]?.boolean ?? true, showsProfile: self[.showProfileNameInMenuBar]?.boolean ?? false,
                checksUpdates: (self[.checkForUpdates] ?? self[.updateOnStartup])?.boolean ?? true, language: self[.languagePreference]?.string,
                additionalMenuItems: self[.showAdditionalMenuItems]?.boolean ?? false, confirmsQuit: self[.showQuitConfirmationMenu]?.boolean ?? true, unsafeUI: self[.unsafeUI]?.boolean ?? false,
                notification: notification)
        }
    }

    private func stick(_ pair: MappingDocument.Device.Pair, interval: Duration) throws(MappingRefusal) -> MappingDocument.Device.Stick {
        let field = "game_pad_\(pair.rawValue)_stick_"
        return try .init(
            deadZone: self[field + "deadzone"]?.number ?? 0.1, deltaThreshold: self[field + "delta_magnitude_detection_threshold"]?.number ?? 0.02,
            continuedThreshold: self[field + "continued_movement_absolute_magnitude_threshold"]?.number ?? 1, interval: self[field + "continued_movement_interval_milliseconds"]?.duration ?? interval)
    }

    private func selected<T: RawRepresentable & CaseIterable & Hashable>(prefix: String) throws(MappingRefusal) -> Set<T> where T.RawValue == String {
        let values = try T.allCases.map { item throws(MappingRefusal) in try (item, self[prefix + item.rawValue]?.boolean ?? false) }
        return Set(values.filter(\.1).map(\.0))
    }

    private func settings(ignoresPointers: Bool) throws(MappingRefusal) -> MappingDocument.Device {
        let pattern = try field(.identifiers).device(profile: true)
        let isExcluded = pattern.vendorID.map(KeyboardRemapper.Policy().excludedVendors.contains) == true
        let ignored = pattern.traits[.gamePad] == true || pattern.traits[.consumerControl] == true || isExcluded || (ignoresPointers && pattern.traits[.pointer] == true)
        let formulas = try MappingDocument.Device.Axis.allCases.map { axis throws(MappingRefusal) in try (axis, self["game_pad_stick_\(axis.rawValue)_formula"]?.expression) }
        return try MappingDocument.Device(
            pattern: pattern, ignored: self[.ignore]?.boolean ?? ignored, mirrorsCapsLock: self[.manipulateCapsLockLED]?.boolean ?? (pattern.traits[.keyboard] == true),
            swapsISOKeys: self[.swapsISOKeys]?.boolean ?? false, ignoresVendorEvents: self[.ignoreVendorEvents]?.boolean ?? false, builtIn: self[.treatAsBuiltInKeyboard]?.boolean ?? false,
            disablesBuiltIn: self[.disableBuiltInKeyboardIfExists]?.boolean ?? false, motionScale: self[.motionScale]?.number ?? 1, wheelScale: self[.wheelScale]?.number ?? 1,
            swapped: selected(prefix: "mouse_swap_"), flipped: selected(prefix: "mouse_flip_"), discarded: selected(prefix: "mouse_discard_"), swapsSticks: self[.gamePadSwapSticks]?.boolean ?? false,
            movement: stick(.xy, interval: .milliseconds(20)), wheels: stick(.wheels, interval: .milliseconds(10)), formulas: Dictionary(uniqueKeysWithValues: formulas).compactMapValues(\.self))
    }

    private var controls: [Self] {
        get throws(MappingRefusal) {
            try self[.hidpp]?[.buttons]?.entries().map { control throws(MappingRefusal) in
                let event = try JSONValue.object([Event.Special.control.rawValue: control.field(.controlID).value])
                let pair = try JSONValue.mapping([.from: event, .to: control.field(.to).value, .enabled: .bool(control[.enabled]?.boolean ?? true)])
                return Self(pair, at: control.path)
            } ?? []
        }
    }

    private var pairs: [Self] {
        get throws(MappingRefusal) {
            switch value {
            case .object(let substitutions):
                return try substitutions.keys.sorted().map { name throws(MappingRefusal) in
                    let target = try field(name)
                    let key = try target.string
                    let outputs: [JSONValue] = key.isEmpty ? [] : [.object([UsageName.Page.keyboard.rawValue: .string(key)])]
                    return Self(.mapping([.from: .object([UsageName.Page.keyboard.rawValue: .string(name)]), .to: .array(outputs)]), at: target.path)
                }
            default: return try entries()
            }
        }
    }

    private func substitutions(for stage: MappingStage, scope: RuleCondition, issues: inout [MappingRefusal]) throws(MappingRefusal) -> [TriggerBinding<MappingAction>] {
        let rows: [Self]
        switch stage {
        case .simpleModifications: rows = try (self[.simpleModifications]?.pairs ?? []) + controls
        case .functionKeys: rows = try self[.fnFunctionKeys]?.pairs ?? []
        case .complexModifications: throw refusal(.unsupported)
        }
        let last = Dictionary(rows.enumerated().compactMap { index, item in item[.from].map { ($0.value, index) } }, uniquingKeysWith: { _, newer in newer })
        let outcomes: [Result<TriggerBinding<MappingAction>, MappingRefusal>] = rows.enumerated().compactMap { index, item -> Result<TriggerBinding<MappingAction>, MappingRefusal>? in
            switch item[.from] {
            case let from? where last[from.value] != index || from.value == .object([:]): nil
            case .some, nil: Result { () throws(MappingRefusal) in try item.pair(stage: stage, scope: scope) }
            }
        }
        issues.append(contentsOf: outcomes.compactMap(\.failure))
        return outcomes.compactMap(\.success)
    }
}

// --- [PROFILES] ------------------------------------------------------------------------

extension MappingValue {
    func profile(asset: [Self]? = nil, name: String = "", issues: inout [MappingRefusal]) throws(MappingRefusal) -> MappingDocument.Profile {
        _ = try record()
        let virtual = self[.virtualKeyboard]
        _ = try virtual?.record()
        let keyboard = try (virtual?[.layout]).flatMap { type throws(MappingRefusal) -> KeyboardReport.StandardType? in try type.string.isEmpty ? nil : type.keyboardType }
        let ignoresPointers = try self[.ignoresPointers]?.boolean ?? true
        let devices = try self[.devices]?.entries() ?? []
        let settings = try devices.map { device throws(MappingRefusal) in try device.settings(ignoresPointers: ignoresPointers) }
        let complex = self[.complexModifications]
        _ = try complex?.record()
        let params = try complex?[.parameters]?.parameters
        let timing = BindingTiming(delay: .milliseconds(500)).applying(params?.timing ?? .init())
        let listed: [Self] = try complex?[.rules]?.entries() ?? []
        let rules: [Self] = asset ?? listed
        let scrollSpeed: Double = params?.scroll ?? 1
        let outcomes: [Result<(MappingRule<MappingAction>, Self), MappingRefusal>] = rules.map { item in Result { () throws(MappingRefusal) in try (item.rule(scrollSpeed: scrollSpeed), item) } }
        issues.append(contentsOf: outcomes.compactMap(\.failure))
        let resolved: [(MappingRule<MappingAction>, Self)] = outcomes.compactMap(\.success)
        let imported: [MappingRule<MappingAction>] = resolved.map { rule, _ in rule }
        let origins: [UUID: Self] = Dictionary(uniqueKeysWithValues: resolved.map { rule, item in (rule.id, item) })
        let scoped: [(Self, RuleCondition)] = zip(devices, settings).map { device, options -> (Self, RuleCondition) in (device, .deviceMatching(options.pattern)) }
        let scopes: [(Self, RuleCondition)] = scoped + [(self, .always)]
        func stage(_ stage: MappingStage, issues: inout [MappingRefusal]) throws(MappingRefusal) -> [MappingRule<MappingAction>] {
            let bindings = try scopes.map { input, condition throws(MappingRefusal) in try input.substitutions(for: stage, scope: condition, issues: &issues) }.flatMap(\.self)
            return bindings.isEmpty ? [] : [MappingRule(bindings: bindings)]
        }
        let ordered: [MappingRule<MappingAction>]
        switch asset {
        case nil:
            let simple = try stage(.simpleModifications, issues: &issues)
            let function = try stage(.functionKeys, issues: &issues)
            ordered = simple + imported + function
        case .some: ordered = imported
        }
        let options = try MappingDocument.Profile.Options(
            keyboard: keyboard, mouseKeyScale: (virtual?[.mouseKeyScale]?.number ?? 100) / 100, showsStickyModifiers: virtual?[.showsStickyModifiers]?.boolean ?? true,
            ignoresPointers: ignoresPointers, openDelay: self[.parameters]?[.openDelay]?.duration ?? .seconds(1), devices: settings)
        return try MappingDocument.Profile(
            name: self[.name]?.string ?? name, selected: self[.selected]?.boolean ?? (asset != nil), options: options, snapshot: RuleSnapshot(rules: ordered, timing: timing), origins: origins)
    }
}
