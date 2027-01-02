internal import Algorithms
internal import Applications
internal import CasePaths
internal import CoreGraphics
internal import CoreHID
internal import CoreTransferable
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import Host
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import NowPlaying
internal import Pointer
internal import Processes
internal import SwiftUI
internal import Tagged
internal import UniformTypeIdentifiers
internal import WindowControl
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct ActionContext: Sendable {
    var press = UUID()
    var edge = PhysicalEvent.Edge.pulse
    var target = ActionTarget.focused
    var location: CGPoint?
    var hit: Result<WindowController.Hit, WindowControlError>?
    var flags = CGEventFlags()
    var hold = Duration.zero
    var device: UUID?
    var trigger: Trigger?
    var event: PhysicalEvent?

    var modifiers: Set<Modifier> { flags.modifiers }
}

@CasePathable nonisolated enum ActionValue: Codable, Hashable, Sendable, Transferable {
    case key(KeyChord)
    case usage(page: UInt16, usage: UInt16)
    case modifiers(Set<Modifier>)
    case sticky(Set<Modifier>)
    case stickyKey(StickyKey)
    case capsLockLED(Bool?)
    case input
    case inputSources([InputSourcePattern])
    case text(Tagged<TypedText, String>?)
    case click(MouseButton, count: Int = 1)
    case move(SIMD2<Double>)
    case scroll(SIMD2<Double>)
    case mouseKey(KeyboardRemapper.MouseKey)
    case motion(KeyboardRemapper.MotionTransform)
    case motionScroll(KeyboardRemapper.MotionScroll)
    case position(Position)
    case application(Tagged<Installation, String>?, placement: WindowCommand.Placement? = nil)
    case url(URL?)
    case file(URL?)
    case shortcut(Tagged<Applications.Shortcuts, String>?)
    case transformSelection(Tagged<Applications.Shortcuts, String>?)
    case command(Tagged<ShellCommand, String>?)
    case userCommand(UserCommand)
    case recentApplication(RecentApplication)
    case notification(Notification)
    case sleep(Duration)
    case window(WindowCommand, target: WindowTarget? = nil)
    case system(System)
    case inputSource(Tagged<KeyboardLayout.InputSource, String>?)
    case level(Level, Double)
    case muteInput
    case connect(Device.ID)
    case disconnect(Device.ID)
    case sequence(Tagged<MacroSettings, UUID>)
    case radialMenu
    case panel
    case status
    case variable(VariableAssignment)
    case message(Tagged<Message, String>?)
    case configuration(URL?)

    struct StickyKey: Codable, Hashable, Sendable {
        var key: UsageName.Flag
        var change: StickyChange
    }

    struct Position: Codable, Hashable, Sendable {
        var x: MappingAction.Coordinate
        var y: MappingAction.Coordinate
        var screen: Int?
        var relativeTo: MappingAction.Origin = .screen
        var fallback: MappingAction.Fallback = .stay
    }

    struct RecentApplication: Codable, Hashable, Sendable {
        var index: Int
        var excluding = ApplicationPattern()
    }

    struct Notification: Codable, Hashable, Sendable {
        var id: String
        var text: String
        var duration: Duration?
    }

    struct UserCommand: Codable, Hashable, Sendable {
        var endpoint: String?
        var payload: JSONValue

        var data: Data { get throws { try JSONEncoder(outputFormatting: [.withoutEscapingSlashes, .sortedKeys]).encode(payload) } }
    }

    init(_ source: MappingAction) {
        self =
            switch source {
            case .usage(let page, let usage): .usage(page: page, usage: usage)
            case .button(let button): .click(button)
            case .doubleClick(let button): .click(button, count: 2)
            case .pointer(let key): .mouseKey(key)
            case .motion(let transform): .motion(transform)
            case .scroll(let scroll): .motionScroll(scroll)
            case .input: .input
            case .variable(let assignment): .variable(assignment)
            case .light(let state): .capsLockLED(state)
            case .sticky(let key, let change): .stickyKey(.init(key: key, change: change))
            case .shell(let command): .command(.init(rawValue: command))
            case .inputSource(let patterns): .inputSources(patterns)
            case .notification(let id, let text, let duration): .notification(.init(id: id, text: text, duration: duration))
            case .userCommand(let endpoint, let payload): .userCommand(.init(endpoint: endpoint, payload: payload))
            case .sleep(.zero): .system(.sleep)
            case .sleep(let delay): .sleep(delay)
            case .open(.identifier(let id)): .application(.init(rawValue: id))
            case .open(.path(let path)): .file(URL(filePath: path))
            case .open(.history(let index, let excluding)): .recentApplication(.init(index: index, excluding: excluding))
            case .position(let x, let y, let screen, let origin, let fallback): .position(.init(x: x, y: y, screen: screen, relativeTo: origin, fallback: fallback))
            }
    }

    enum TypedText {}
    enum Message {}
    enum ShellCommand {}

    enum System: String, CaseIterable, Codable, Sendable { case missionControl, expose, showDesktop, screenshot, lock, sleep, mute, pause, resume, skipBack, skipForward }

    enum Level: String, CaseIterable, Codable, Sendable {
        case volume, brightness, keyboard

        static let scale = NumericScale(in: BatteryLevel.percentage, step: 1)

        var kind: Kind {
            switch self {
            case .volume: Kind(.level(self), .system, "Volume", "speaker.wave.2.fill")
            case .brightness: Kind(.level(self), .system, "Brightness", "sun.max")
            case .keyboard: Kind(.level(self), .system, "Keyboard brightness", "light.max")
            }
        }
    }

    enum Group: CaseIterable, Sendable {
        case keys, pointer, open, windows, system, devices, automation

        var title: LocalizedStringResource {
            switch self {
            case .keys: "Keys"
            case .pointer: "Pointer"
            case .open: "Open"
            case .windows: "Windows"
            case .system: "System"
            case .devices: "Devices"
            case .automation: "Automation"
            }
        }
    }

    struct Kind: Hashable, Identifiable, Sendable {
        enum ID: Hashable, Sendable {
            case action(any PartialKeyPath<ActionValue.AllCasePaths> & Sendable)
            case system(System)
            case level(Level)
            case window(WindowCommand)
        }

        let id: ID
        let group: Group
        let title: LocalizedStringResource
        let symbol: String
        let isInline: Bool

        init(_ id: ID, _ group: Group, _ title: LocalizedStringResource, _ symbol: String, isInline: Bool = false) {
            (self.id, self.group, self.title, self.symbol, self.isInline) = (id, group, title, symbol, isInline)
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(for: Self.self, contentType: .binaryPropertyList, encoder: PropertyListEncoder(), decoder: PropertyListDecoder()).visibility(.ownProcess)
    }
}

// --- [DECLARATIONS] --------------------------------------------------------------------

nonisolated extension ActionValue {
    struct Descriptor: Sendable {
        enum Availability: Sendable { case command, saved, editor }

        let kind: Kind
        let title: LocalizedStringResource
        let symbol: String
        let opposite: ActionValue?
        let availability: Availability
        let option: ActionOption.ID?
        let mapping: Mapping
        let emitsKeys: Bool

        let name: @MainActor @Sendable (Session) -> LocalizedStringResource
        let label: @MainActor @Sendable (Session) -> LocalizedStringResource
        let run: @MainActor @Sendable (Actions.Invocation) async throws -> Void
        let release: @MainActor @Sendable (Actions.Invocation) async throws -> Void

        init(
            _ kind: Kind, title: LocalizedStringResource? = nil, symbol: String? = nil, opposite: ActionValue? = nil, availability: Availability = .saved, option: ActionOption.ID? = nil,
            mapping: Mapping = Mapping(), emitsKeys: Bool = false, name: (@MainActor @Sendable (Session) -> LocalizedStringResource?)? = nil,
            label: (@MainActor @Sendable (Session) -> LocalizedStringResource)? = nil, release: @escaping @MainActor @Sendable (Actions.Invocation) async throws -> Void = { try $0.release() },
            run: @escaping @MainActor @Sendable (Actions.Invocation) async throws -> Void
        ) {
            (self.kind, self.title, self.symbol, self.opposite) = (kind, title ?? kind.title, symbol ?? kind.symbol, opposite)
            (self.availability, self.option, self.run, self.release) = (availability, option, run, release)
            (self.mapping, self.emitsKeys) = (mapping, emitsKeys)
            self.name = { name?($0) ?? title ?? kind.title }
            self.label = label ?? { _ in kind.title }
        }
    }

    struct Definition: Sendable {
        let kind: Kind?
        let choices: @MainActor @Sendable (Session) -> [ActionValue]
        let key: StringCodingKey
        let encode: @Sendable (ActionValue) -> (@Sendable (any Encoder) throws -> Void)?
        let decode: @Sendable (any Decoder) throws -> ActionValue
        let describe: @Sendable (ActionValue) -> Descriptor?
    }

    struct Catalog<Row: View>: Sendable {
        let definitions: [Definition]
        let edit: @MainActor @Sendable (ActionEditor) -> Row
    }

    private static func join<each Row: View>(_ parts: repeat Catalog<each Row>) -> Catalog<TupleView<(repeat each Row)>> {
        var definitions: [Definition] = []
        repeat definitions.append(contentsOf: (each parts).definitions)
        return Catalog(definitions: definitions) { editor in TupleView((repeat (each parts).edit(editor))) }
    }

    private static func define<Member: Sendable, Row: View>(
        _ key: any KeyPath<AllCasePaths, AnyCasePath<Self, Member>> & Sendable, _ coding: Coding<Member>, kind: Kind? = nil, choices: @escaping @MainActor @Sendable (Session) -> [Member],
        describe: @escaping @Sendable (Member) -> Descriptor, @ViewBuilder edit: @escaping @MainActor @Sendable (ActionEditor, Binding<Member>) -> Row = { _, _ in EmptyView() }
    ) -> Catalog<Row?> {
        let path = allCasePaths[keyPath: key]
        let definition = Definition(
            kind: kind, choices: { choices($0).map(path.embed) }, key: coding.key,
            encode: { action in
                path.extract(from: action).map { member in
                    { @Sendable encoder in
                        var fields = encoder.container(keyedBy: StringCodingKey.self)
                        try coding.write(member, &fields)
                    }
                }
            }, decode: { path.embed(try coding.read($0.container(keyedBy: StringCodingKey.self))) }, describe: { path.extract(from: $0).map(describe) })
        return Catalog(definitions: [definition]) { editor in editor.$action[case: \.[dynamicMember: key]].map { edit(editor, $0) } }
    }

    private static func action<Member: Sendable, Row: View>(
        _ key: any KeyPath<AllCasePaths, AnyCasePath<Self, Member>> & Sendable, _ coding: Coding<Member>, _ group: Group, _ title: LocalizedStringResource, _ symbol: String,
        choices: @escaping @MainActor @Sendable (Session) -> [Member], availability: Descriptor.Availability = .saved, isInline: Bool = false, emitsKeys: Bool = false,
        mapping: @escaping @Sendable (Member) -> Mapping = { _ in Mapping() }, named: @escaping @Sendable (Member) -> LocalizedStringResource? = { _ in nil },
        opposite: @escaping @Sendable (Member) -> Self? = { _ in nil },
        name: @escaping @MainActor @Sendable (Session, Member, LocalizedStringResource) -> LocalizedStringResource? = { _, _, _ in nil },
        label: @escaping @MainActor @Sendable (Session, Member, LocalizedStringResource) -> LocalizedStringResource? = { _, _, _ in nil },
        release: @escaping @MainActor @Sendable (Actions.Invocation, Member) async throws -> Void = { invocation, _ in try invocation.release() },
        run: @escaping @MainActor @Sendable (Actions.Invocation, Member) async throws -> Void,
        @ViewBuilder edit: @escaping @MainActor @Sendable (ActionEditor, Binding<Member>) -> Row = { _, _ in EmptyView() }
    ) -> Catalog<Row?> {
        let kind = Kind(.action(key), group, title, symbol, isInline: isInline)
        return define(
            key, coding, kind: kind, choices: choices,
            describe: { member in
                let title = named(member) ?? kind.title
                return Descriptor(
                    kind, title: title, opposite: opposite(member), availability: availability, mapping: mapping(member), emitsKeys: emitsKeys, name: { name($0, member, title) },
                    label: { label($0, member, kind.title) ?? kind.title }, release: { try await release($0, member) }, run: { try await run($0, member) })
            }, edit: edit)
    }

    var descriptor: Descriptor {
        switch Self.catalog.definitions.firstNonNil({ $0.describe(self) }) {
        case let value?: value
        case nil: preconditionFailure("Unregistered action \(self)")
        }
    }

    @MainActor private static func emit<Member>(_ invocation: Actions.Invocation, _: Member) throws { try invocation.emit() }

    @MainActor private static func modify(_ invocation: Actions.Invocation, _ flags: Set<Modifier>) async throws { try await invocation.output.press(flags, for: invocation) }

    private static let keys = join(
        action(
            \.key, .value("key"), .keys, "Keystroke", "command", choices: { _ in [.init(.special(.escape))] }, isInline: true, emitsKeys: true,
            mapping: { chord in
                let trigger: Trigger? =
                    switch chord.key {
                    case .code(let code): .keyCode(code)
                    case .special(let key): .keyCode(key.codes.key)
                    case .character: nil
                    }
                return Mapping(trigger: trigger, modifiers: CGEventFlags(chord.modifiers))
            }, named: { "\($0.description)" }, run: type, edit: { _, key in ShortcutRecorder("Keystroke", shortcut: Binding(key), requiresPrimaryModifier: false) }),
        action(
            \.usage, .usage, .keys, "HID key", "keyboard", choices: { _ in [(HIDUsage.KeyboardOrKeypadUsage.page, HIDUsage.KeyboardOrKeypadUsage.keyboardEscape.rawValue)] }, emitsKeys: true,
            mapping: { code in
                let output = KeyboardRemapper.Output.key(page: code.page, usage: code.usage)
                return Mapping(output: output, trigger: output.trigger)
            }, named: { "HID page \($0.page), usage \($0.usage)" }, name: { _, code, _ in "\(Trigger.key(page: code.page, usage: code.usage).title)" }, release: emit, run: emit,
            edit: { editor, code in editor.usage(code) }),
        action(
            \.modifiers, .value("modifiers"), .keys, "Hold modifiers", "arrow.down.right.and.arrow.up.left", choices: { _ in [[.command]] }, emitsKeys: true,
            mapping: { .init(output: .modifiers($0), modifiers: CGEventFlags($0)) }, named: { "Hold \($0.symbols)" }, release: modify, run: modify, edit: { editor, flags in editor.modifiers(flags) }),
        action(
            \.sticky, .value("sticky"), .keys, "Sticky modifiers", "hand.tap", choices: { _ in [[.shift]] }, emitsKeys: true, mapping: { .init(output: .sticky($0), modifiers: CGEventFlags($0)) },
            named: { "Sticky \($0.symbols)" }, release: emit, run: emit, edit: { editor, flags in editor.modifiers(flags) }),
        action(
            \.capsLockLED, .optional("capsLockLED"), .keys, "Caps Lock light", "capslock", choices: { _ in [true] }, mapping: { .init(output: .light($0)) },
            named: { state in
                switch state {
                case true?: "Turn Caps Lock light on"
                case false?: "Turn Caps Lock light off"
                case nil: "Follow Caps Lock"
                }
            }, opposite: { $0.map { .capsLockLED(!$0) } }, release: emit, run: emit,
            edit: { _, light in ActionEditor.choice("Caps Lock light", light, (nil, "Follow Caps Lock"), (true, "On"), (false, "Off")) }),
        action(
            \.input, .empty("input"), .keys, "Original input", "arrowshape.turn.up.right", choices: { _ in [()] }, emitsKeys: true, mapping: { _ in .init(output: .input) }, release: emit, run: emit,
            edit: { _, _ in Text("Uses the event that triggered this rule.") }),
        action(
            \.stickyKey, .value("stickyKey"), .keys, "Sticky key", "hand.tap", choices: { _ in [.init(key: .modifier(.shift, .left), change: .toggle)] }, emitsKeys: true,
            mapping: { .init(output: MappingAction.sticky($0.key, $0.change).output, modifiers: $0.key.flags) }, named: { "Sticky \($0.key.name ?? "") · \($0.change.rawValue)" }, release: emit,
            run: emit, edit: { editor, value in editor.sticky(value) }),
        action(
            \.inputSources, .value("inputSources"), .keys, "Match input source", "globe", choices: { _ in [[.init()]] },
            run: { invocation, patterns in try invocation.require(InputSourcePattern.first(of: patterns)).select() }, edit: { editor, patterns in editor.sources(patterns) }),
        action(\.text, .optional("text"), .keys, "Typed text", "character.cursor.ibeam", choices: { _ in [nil] }, isInline: true, run: type, edit: { editor, text in editor.text(text) }),
        action(
            \.inputSource, .optional("inputSource"), .keys, "Input source", "globe",
            choices: { _ in [(KeyboardLayout.InputSource.current ?? KeyboardLayout.InputSource.selectable.first).map { .init(rawValue: $0.id) }] },
            name: { _, id, _ in id.flatMap { KeyboardLayout.InputSource.source(id: $0.rawValue)?.localizedName }.map { "\($0)" } },
            run: { invocation, id in try invocation.require(id.flatMap { KeyboardLayout.InputSource.source(id: $0.rawValue) }).select() },
            edit: { _, source in
                SearchPicker("Source", KeyboardLayout.InputSource.selectable.map { Identified($0, id: \.id) }, selection: .init(source.rawValue), prompt: "Unavailable input source") { choice in
                    PickerOption(choice.value.localizedName ?? choice.id, keywords: choice.value.languages + [choice.id])
                }
            }))

    @MainActor private static func postClick(_ invocation: Actions.Invocation, _ click: (MouseButton, count: Int)) async throws {
        switch (click.0.cgMouseButton, invocation.context.edge) {
        case (nil, _): try invocation.emit()
        case (_, .up), (_, .cancel): try invocation.release()
        default: try await invocation.output.click(click.0, count: click.count, for: invocation)
        }
    }

    private static let pointer = join(
        action(
            \.position, .value("position"), .pointer, "Position pointer", "scope", choices: { _ in [.init(x: .percent(50), y: .percent(50))] }, run: { try await $0.position($1) },
            edit: { editor, target in
                editor.coordinate("Horizontal", target.x)
                editor.coordinate("Vertical", target.y)
                ActionEditor.choice("Relative to", target.relativeTo, (.screen, "Screen"), (.focusedWindow, "Focused window"))
                ActionEditor.choice("Without a window", target.fallback, (.stay, "Stay in place"), (.screen, "Use screen")).disabled(target.relativeTo.wrappedValue == .screen)
                editor.optional("Specific screen", target.screen, initial: 0) { editor.index("Screen index", $0) }
            }),
        action(
            \.mouseKey, .value("mouseKey"), .pointer, "Mouse key", "computermouse", choices: { _ in [.init()] }, mapping: { .init(output: .pointer($0), delta: $0.movement) }, release: emit, run: emit,
            edit: { editor, key in
                editor.delta(key.movement, "Move horizontally", "Move vertically")
                editor.delta(key.wheel, "Scroll horizontally", "Scroll vertically")
                NumberField("Speed multiplier", value: key.speed)
                editor.buttons("Buttons", selection: .init(key.buttons), including: key.buttons.wrappedValue)
            }),
        action(
            \.motion, .value("motion"), .pointer, "Transform motion", "arrow.triangle.swap", choices: { _ in [.init()] }, mapping: { .init(output: .motion($0)) }, release: emit, run: emit,
            edit: { editor, axes in
                editor.axes("Movement", axes.movement)
                editor.axes("Wheel", axes.wheel)
            }),
        action(
            \.motionScroll, .value("motionScroll"), .pointer, "Scroll with pointer movement", "scroll", choices: { _ in [.init()] }, mapping: { .init(output: .scroll($0)) }, release: emit, run: emit,
            edit: { editor, scroll in
                NumberField("Speed multiplier", value: scroll.speed)
                Toggle("Momentum", isOn: scroll.momentum)
                NumberFields(("Threshold", scroll.threshold), ("Direction lock", scroll.directionLock), format: .number)
                editor.duration("Recent motion", scroll.recentDuration)
                editor.duration("Scroll interval", scroll.interval)
            }),
        action(
            \.click, .click, .pointer, "Click", "cursorarrow.click", choices: { _ in [(.left, 1)] },
            mapping: { click in
                let output: KeyboardRemapper.Output =
                    switch click.count {
                    case 1: .pointer(.init(buttons: [click.0]))
                    default: .deferred
                    }
                return Mapping(output: output, trigger: .button(click.0))
            }, named: { "Click \($0.count) times" }, name: { _, click, _ in "\(Trigger.button(click.0).title) × \(click.count)" }, release: postClick, run: postClick,
            edit: { editor, click in editor.button(click) }),
        action(
            \.move, .value("move"), .pointer, "Move pointer", "cursorarrow", choices: { [.init(x: $0.store.snapshot.timing.dragDistance, y: 0)] },
            mapping: { .init(output: .pointer(.init(movement: $0)), trigger: .movement, delta: $0) }, named: { "Move pointer by \($0.x), \($0.y)" }, opposite: { .move(-$0) },
            run: { try await $0.output.move($1, for: $0) }, edit: { editor, delta in editor.delta(delta) }),
        action(
            \.scroll, .value("scroll"), .pointer, "Scroll", "scroll", choices: { _ in [.init(x: 0, y: Motion.pointsPerLine)] },
            mapping: { delta in
                let axis: ScrollAxis =
                    switch abs(delta.x) {
                    case ...abs(delta.y): .vertical
                    default: .horizontal
                    }
                return Mapping(output: .pointer(.init(wheel: delta)), trigger: .wheel(axis), delta: delta)
            }, named: { "Scroll by \($0.x), \($0.y)" }, opposite: { .scroll(-$0) }, run: { try await $0.output.scroll($1, for: $0) }, edit: { editor, delta in editor.delta(delta) }))

    @MainActor private static func type<Member>(_ invocation: Actions.Invocation, _: Member) async throws { try await invocation.output.type(invocation) }

    private static let opening = join(
        action(
            \.recentApplication, .value("recentApplication"), .open, "Recent application", "clock.arrow.circlepath", choices: { _ in [.init(index: 1)] }, named: { "Recent application \($0.index)" },
            run: { try $0.activate($1) },
            edit: { editor, value in
                editor.index("History index", value.index)
                editor.patterns("Exclude bundle identifiers", value.excluding.identifiers)
                editor.patterns("Exclude executable paths", value.excluding.executables)
            }),
        action(
            \.application, .application, .open, "Application", "app", choices: { [($0.motion.application.map { .init(rawValue: $0) }, nil)] },
            name: { session, app, _ in
                let name = ApplicationLabel.title(app.0.flatMap { session.actions.applicationNames[$0.rawValue] })
                return app.placement.map { "\(name) · \($0.descriptor.title)" } ?? "\(name)"
            }, run: { invocation, app in try await invocation.open(invocation.require(app.0).rawValue, placement: app.placement) },
            edit: { editor, app in
                ApplicationPicker(selection: .init(app.0.rawValue))
                WindowPlacementField(placement: app.placement, grid: editor.session.placementGrid, controller: editor.session.windows)
            }),
        action(
            \.url, .optional("url"), .open, "URL", "link", choices: { _ in [nil] }, isInline: true, named: { $0.map { "\($0.absoluteString)" } }, run: open,
            edit: { _, url in TextField("URL", value: url, format: .url) }),
        action(
            \.file, .optional("file"), .open, "File", "doc", choices: { _ in [nil] }, isInline: true, named: { $0.map { "\($0.lastPathComponent)" } }, run: open,
            edit: { editor, url in editor.file(url) }),
        action(
            \.shortcut, .optional("shortcut"), .open, "Shortcut", "wand.and.stars", choices: { _ in [nil] }, isInline: true, named: shortcutName,
            run: { try await $0.session.shortcuts.run($0.require($1).rawValue) }, edit: { editor, name in editor.shortcut(name) }),
        action(
            \.transformSelection, .optional("transformSelection"), .open, "Selection through Shortcut", "text.insert", choices: { _ in [nil] }, isInline: true, named: shortcutName,
            run: { try await $0.session.shortcuts.transformSelection(using: $0.require($1).rawValue) }, edit: { editor, name in editor.shortcut(name) }),
        action(
            \.command, .optional("command"), .open, "Command", "terminal", choices: { _ in [nil] }, isInline: true,
            run: { invocation, command in try await invocation.owner.shell.run(invocation.require(command).rawValue, shutDownWithin: invocation.session.devices.timing.request) },
            edit: { editor, text in editor.text(text) }))

    private static func shortcutName(_ name: Tagged<Applications.Shortcuts, String>?) -> LocalizedStringResource? { name.map { "\($0.rawValue)" } }

    @MainActor private static func open(_ invocation: Actions.Invocation, _ url: URL?) async throws { _ = try await Installation.open(invocation.require(url)) }

    private static let windows = define(
        \.window, .window, choices: { session in [(.place(.grid(session.placementGrid)), nil)] + WindowCommand.catalog.map { ($0.command, nil) } },
        describe: { selection in
            let command = selection.0
            let description = command.descriptor
            let group: Group = command[case: \.space].map { _ in .system } ?? .windows
            let family = description.group
            let kind = Kind(
                family.map { $0.choices.first.map(Kind.ID.window) ?? .action(\.window) } ?? .window(command), group, family?.title ?? description.title, family?.symbol ?? description.symbol)
            let entity = description.entity
            return Descriptor(
                kind, title: description.title, symbol: description.symbol, opposite: description.opposite.map { .window($0, target: selection.target) },
                availability: entity.map { _ in .command } ?? .saved, option: entity.map { .window($0.id) }, label: { _ in description.grid.map { _ in kind.title } ?? description.title },
                run: { try await $0.execute(command, target: selection.target) })
        }, edit: { editor, window in WindowCommandField(command: window.0, target: window.target, controller: editor.session.windows) })

    private static let systemActions = join(
        action(
            \.sleep, .value("sleep"), .system, "Delayed sleep", "moon", choices: { _ in [.milliseconds(500)] }, run: { $0.sleep(after: $1) }, edit: { editor, delay in editor.duration("Delay", delay) }
        ), define(\.system, .value("system"), choices: { _ in System.allCases }, describe: { $0.descriptor }),
        define(
            \.level, .level, choices: { _ in Level.allCases.map { ($0, Level.scale.value(at: 0.5)) } },
            describe: { level in
                let kind = level.0.kind
                return Descriptor(kind, title: "\(kind.title) \(level.1.formatted(.percent.scale(1)))", run: { try await $0.set(level.0, to: level.1) })
            }, edit: { _, level in ValueSlider(level.wrappedValue.0.kind.title, selection: .value(level.1), scale: Level.scale, unit: Text("%")) }),
        action(
            \.muteInput, .empty("muteInput"), .system, "Mute the microphone", "mic.slash", choices: { _ in [()] }, availability: .command, opposite: { _ in .muteInput },
            run: { invocation, _ in invocation.session.indicators.muted(try await AudioDevice.toggleInputMute()) }))

    private static func connection(
        _ key: any KeyPath<AllCasePaths, AnyCasePath<Self, Device.ID>> & Sendable, _ coding: Coding<Device.ID>, _ title: LocalizedStringResource, _ symbol: String, connected: Bool,
        opposite: @escaping @Sendable (Device.ID) -> Self
    ) -> Catalog<some View> {
        @MainActor @Sendable func name(_ session: Session, _ id: Device.ID, _ title: LocalizedStringResource) -> LocalizedStringResource? { session.devices.all[id: id].map { "\(title) \($0.name)" } }
        return action(
            key, coding, .devices, title, symbol, choices: { $0.devices.all.filter { $0.canToggleConnection && $0.pairing?.isConnected == !connected }.map(\.id) }, availability: .command,
            opposite: opposite, name: name, label: name, run: { try await $0.session.devices.setConnected(connected, for: $1) }, edit: { editor, device in editor.device(device) })
    }

    private static let devices = join(
        connection(\.connect, .value("connect"), "Connect", "link", connected: true, opposite: Self.disconnect),
        connection(\.disconnect, .value("disconnect"), "Disconnect", "minus.circle", connected: false, opposite: Self.connect))

    @MainActor private static func macroName(_ session: Session, _ id: Tagged<MacroSettings, UUID>, _: LocalizedStringResource) -> LocalizedStringResource? {
        session.store.macros.entries[id: id.rawValue].map { "\($0.known.name)" } ?? "Missing macro"
    }

    @MainActor private static func assign(_ invocation: Actions.Invocation, _ assignment: VariableAssignment) { invocation.session.input.assign(assignment, edge: invocation.context.edge) }

    @MainActor private static func menu(_ invocation: Actions.Invocation, _: Void) async throws { try await invocation.radialMenu() }

    private static let automation = join(
        action(
            \.notification, .value("notification"), .automation, "Notification", "bell", choices: { _ in [.init(id: "", text: "")] }, named: { "Notification \($0.id) · \($0.text)" },
            run: { $0.notify($1) },
            edit: { editor, value in
                TextField("Identifier", text: value.id)
                TextField("Message", text: value.text, prompt: Text("Leave empty to dismiss"), axis: .vertical)
                editor.optional("Dismiss automatically", value.duration, initial: .seconds(editor.session.settings.indicators.seconds)) { editor.duration("Duration", $0) }
            }),
        action(
            \.userCommand, .value("userCommand"), .automation, "Send JSON to socket", "arrow.up.message", choices: { _ in [.init(payload: .object([:]))] }, run: { try $0.send($1) },
            edit: { editor, value in editor.userCommand(value) }),
        action(
            \.sequence, .value("sequence"), .automation, "Macro", "wand.and.stars", choices: { $0.store.macros.entries.map { .init(rawValue: $0.id) } }, availability: .editor, name: macroName,
            label: macroName, release: { try $0.finish($1) }, run: { try $0.play($1) },
            edit: { editor, macro in
                SearchPicker("Macro", editor.session.store.macros.entries.elements.filter { !editor.excluding.contains($0.id) }, selection: .init(macro.rawValue), prompt: "Unavailable macro") {
                    choice in PickerOption(choice.known.name)
                }
            }),
        action(
            \.panel, .empty("panel"), .automation, "Show Panel", "menubar.rectangle", choices: { _ in [()] }, availability: .command,
            run: { invocation, _ in invocation.session.navigation.panels.detach() }),
        action(\.radialMenu, .empty("ring"), .automation, "Radial menu", "circle.grid.cross", choices: { _ in [()] }, availability: .command, release: menu, run: menu),
        action(
            \.status, .empty("status"), .automation, "Show status", "inset.filled.rectangle", choices: { _ in [()] }, availability: .command,
            run: { invocation, _ in invocation.session.indicators.preview(.connected) }),
        action(
            \.variable, .assignment, .automation, "Set a variable", "square.3.layers.3d", choices: { _ in [.init(name: "", down: .set(1))] }, mapping: { .init(output: .variable($0)) },
            named: { assignment in
                switch assignment.down {
                case .set(let value): "Set \(assignment.name) to \(value.description)"
                case .expression(let expression): "Set \(assignment.name) to \(expression.source)"
                case .sequence(let changes): "Apply \(changes.count) changes to \(assignment.name)"
                case .unchanged: "Keep \(assignment.name) unchanged"
                case .unset: "Unset \(assignment.name)"
                }
            }, release: assign, run: assign, edit: { editor, value in editor.assignment(value) }),
        action(
            \.message, .optional("message"), .automation, "Message", "text.bubble", choices: { _ in [nil] }, isInline: true,
            release: { invocation, _ in invocation.session.indicators.dismiss(invocation.context.press) },
            run: { invocation, text in
                let context = invocation.context
                let press: UUID? =
                    switch context.edge {
                    case .down: context.press
                    case .pulse, .change, .up, .cancel: nil
                    }
                try invocation.session.indicators.present(.init(.label(invocation.require(text).rawValue, invocation.action.descriptor.symbol), press: press))
            }, edit: { editor, text in editor.text(text) }),
        action(
            \.configuration, .configuration, .automation, "Select configuration", "switch.2", choices: { [$0.store.url] }, availability: .editor,
            named: { $0.map { url in "\(url.scheme.map { _ in DocumentReference(url).name } ?? url.path(percentEncoded: false))" } },
            run: { invocation, url in try await invocation.session.store.open(invocation.require(invocation.session.configuration(for: url))) },
            edit: { editor, url in
                let selection = Binding(get: { editor.session.configuration(for: url.wrappedValue) }, set: { url.wrappedValue = $0 })
                SearchPicker("Configuration", editor.session.store.documents, selection: .init(selection), prompt: "Missing configuration") { PickerOption($0.name) }
            }))

    static let catalog = join(keys, pointer, opening, windows, systemActions, devices, automation)
}

nonisolated extension ActionValue.System {
    fileprivate var descriptor: ActionValue.Descriptor {
        func command(
            _ title: LocalizedStringResource, _ symbol: String, _ opposite: Self? = nil, run: @escaping @MainActor @Sendable (Actions.Invocation) async throws -> Void
        ) -> ActionValue.Descriptor { .init(.init(.system(self), .system, title, symbol), opposite: opposite.map(ActionValue.system), availability: .command, run: run) }
        return switch self {
        case .missionControl: command("Mission Control", "rectangle.3.group") { _ in try Dock.show(.missionControl) }
        case .expose: command("App Exposé", "rectangle.grid.2x2") { _ in try Dock.show(.applicationWindows) }
        case .showDesktop: command("Show Desktop", "desktopcomputer") { _ in try Dock.show(.desktop) }
        case .screenshot: command("Screenshot", "camera.viewfinder") { try await $0.open(Installation.screenshotLauncherIdentifier) }
        case .lock: command("Lock screen", "lock") { _ in try LoginSession.lock() }
        case .sleep: command("Sleep", "moon") { _ in try SystemSleep.request() }
        case .mute:
            command("Mute or unmute audio", "speaker.slash", self) { invocation in
                try await invocation.owner.menu.finishEditing(.volume)
                _ = try await ActionError.require(AudioOutput.current, or: .level(.volume)).apply(.toggleMute)
            }
        case .pause: command("Pause", "pause", .resume) { try await $0.session.playback.control(.pause) }
        case .resume: command("Resume", "play", .pause) { try await $0.session.playback.control(.resume) }
        case .skipBack: command("Skip back", "gobackward", .skipForward) { try await $0.session.playback.control(.skip(by: .seconds(-$0.session.settings.indicators.interval.rawValue))) }
        case .skipForward: command("Skip forward", "goforward", .skipBack) { try await $0.session.playback.control(.skip(by: .seconds($0.session.settings.indicators.interval.rawValue))) }
        }
    }
}

// --- [CODING] --------------------------------------------------------------------------

nonisolated extension ActionValue {
    private struct Coding<Member>: Sendable {
        let key: StringCodingKey
        let read: @Sendable (KeyedDecodingContainer<StringCodingKey>) throws -> Member
        let write: @Sendable (Member, inout KeyedEncodingContainer<StringCodingKey>) throws -> Void

        static func value(_ key: StringCodingKey) -> Self where Member: Codable { .init(key: key, read: { try $0.decode(Member.self, forKey: "_0") }, write: { try $1.encode($0, forKey: "_0") }) }

        static func optional<Value: Codable>(_ key: StringCodingKey) -> Self where Member == Value? {
            .init(key: key, read: { try $0.decodeIfPresent(Value.self, forKey: "_0") }, write: { try $1.encodeIfPresent($0, forKey: "_0") })
        }

        static func empty(_ key: StringCodingKey) -> Self where Member == Void { .init(key: key, read: { _ in () }, write: { _, _ in }) }

        static var usage: Coding<(page: UInt16, usage: UInt16)> {
            .init(
                key: "usage", read: { try ($0.decode(forKey: "page"), $0.decode(forKey: "usage")) },
                write: { code, fields in
                    try fields.encode(code.page, forKey: "page")
                    try fields.encode(code.usage, forKey: "usage")
                })
        }

        static var click: Coding<(MouseButton, count: Int)> {
            .init(
                key: "click", read: { try ($0.decode(forKey: "_0"), $0.decode(forKey: "count")) },
                write: { click, fields in
                    try fields.encode(click.0, forKey: "_0")
                    try fields.encode(click.count, forKey: "count")
                })
        }

        static var level: Coding<(Level, Double)> {
            .init(
                key: "level", read: { try ($0.decode(forKey: "_0"), $0.decode(forKey: "_1")) },
                write: { level, fields in
                    try fields.encode(level.0, forKey: "_0")
                    try fields.encode(level.1, forKey: "_1")
                })
        }

        static var window: Coding<(WindowCommand, target: WindowTarget?)> {
            .init(
                key: "window", read: { try ($0.decode(forKey: "_0"), $0.decodeIfPresent(WindowTarget.self, forKey: "target")) },
                write: { window, fields in
                    try fields.encode(window.0, forKey: "_0")
                    try fields.encodeIfPresent(window.target, forKey: "target")
                })
        }

        static var application: Coding<(Tagged<Installation, String>?, placement: WindowCommand.Placement?)> {
            .init(
                key: "application", read: { try ($0.decodeIfPresent(Tagged<Installation, String>.self, forKey: "_0"), $0.decodeIfPresent(WindowCommand.Placement.self, forKey: "placement")) },
                write: { application, fields in
                    try fields.encodeIfPresent(application.0, forKey: "_0")
                    try fields.encodeIfPresent(application.placement, forKey: "placement")
                })
        }

        static var assignment: Coding<VariableAssignment> {
            .init(
                key: "variable",
                read: { fields in
                    let name = try fields.decodeIfPresent(String.self, forKey: "_0") ?? ""
                    let down = try fields.decodeIfPresent(VariableAssignment.Mutation.self, forKey: "down") ?? .set(.integer(fields.decode(Int64.self, forKey: "_1")))
                    return try .init(name: name, down: down, up: fields.decodeIfPresent(VariableAssignment.Mutation.self, forKey: "up"))
                },
                write: { assignment, fields in
                    try fields.encode(assignment.name, forKey: "_0")
                    switch assignment.down {
                    case .set(.integer(let value)): try fields.encode(value, forKey: "_1")
                    case .set(.boolean), .set(.string), .expression, .unset, .unchanged, .sequence: try fields.encode(assignment.down, forKey: "down")
                    }
                    try fields.encodeIfPresent(assignment.up, forKey: "up")
                })
        }

        static var configuration: Coding<URL?> {
            .init(
                key: "configuration",
                read: { fields in
                    try fields.decodeIfPresent(String.self, forKey: "_0").flatMap { name in
                        switch URL(string: name) {
                        case let url? where url.isFileURL: return url
                        default:
                            var components = URLComponents()
                            components.path = name
                            return components.url
                        }
                    }
                }, write: { reference, fields in try fields.encodeIfPresent(reference.map { url in url.scheme.map { _ in url.absoluteString } ?? url.path(percentEncoded: false) }, forKey: "_0") })
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: StringCodingKey.self)
        let keys = container.allKeys
        switch (keys.count, keys.first.flatMap { key in Self.catalog.definitions.first { $0.key == key } }) {
        case (1, let definition?): self = try definition.decode(container.superDecoder(forKey: definition.key))
        default: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Expected one known action"))
        }
    }

    func encode(to encoder: any Encoder) throws {
        let match = Self.catalog.definitions.firstNonNil { definition in definition.encode(self).map { (definition.key, $0) } }
        switch match {
        case (let key, let write)?:
            var container = encoder.container(keyedBy: StringCodingKey.self)
            try write(container.superEncoder(forKey: key))
        case nil: throw EncodingError.invalidValue(self, .init(codingPath: encoder.codingPath, debugDescription: "Unknown action"))
        }
    }
}
