internal import CasePaths
internal import CoreGraphics
internal import CoreTransferable
internal import Desktop
internal import Foundation
internal import InputMapping
internal import Interface
internal import Keyboard
internal import Pointer
internal import UniformTypeIdentifiers
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct ActionContext: Sendable {
    var press = UUID()
    var edge = InputEdge.pulse
    var target = InputTarget.focused
    var location: CGPoint?
    var modifiers: Set<Modifier> = []
    var hold = Duration.zero
    var device: UUID?
    var trigger: InputTrigger?
}

@CasePathable nonisolated enum ActionValue: Codable, Hashable, Sendable, Transferable {
    case key(KeyChord)
    case usage(page: UInt16, usage: UInt16)
    case modifiers(Set<Modifier>)
    case sticky(Set<Modifier>)
    case capsLockLED(Bool)
    case text(String)
    case click(MouseButton, count: Int = 1)
    case move(SIMD2<Double>)
    case scroll(SIMD2<Double>)
    case application(String, placement: WindowCommand.Placement? = nil)
    case url(URL)
    case file(URL)
    case shortcut(String)
    case transformSelection(String)
    case command(String)
    case window(WindowCommand)
    case system(System)
    case inputSource(String)
    case level(Level, Double)
    case muteInput
    case connect(UUID)
    case disconnect(UUID)
    case sequence(UUID)
    case ring
    case panel
    case status
    case variable(String, Int)
    case message(String)
    case configuration(String)

    enum System: String, CaseIterable, Codable, Sendable { case missionControl, expose, screenshot, lock, sleep, mute, pause, resume, skipBack, skipForward }

    enum Level: String, CaseIterable, Codable, Sendable {
        case volume, brightness, keyboard

        static let scale = NumericScale(in: 0...100, step: 1)

        var kind: Kind { Kind(.level(self), .system, title, symbol) }

        var title: String {
            switch self {
            case .volume: "Volume"
            case .brightness: "Brightness"
            case .keyboard: "Keyboard brightness"
            }
        }

        var symbol: String {
            switch self {
            case .volume: "speaker.wave.2.fill"
            case .brightness: "sun.max"
            case .keyboard: "light.max"
            }
        }
    }

    enum Group: String, CaseIterable, Sendable {
        case keys = "Keys"
        case pointer = "Pointer"
        case open = "Open"
        case windows = "Windows"
        case system = "System"
        case devices = "Devices"
        case automation = "Automation"
    }

    struct Kind: Hashable, Identifiable, Sendable {
        enum ID: Hashable, Sendable {
            case key, usage, modifiers, sticky, capsLockLED, text, click, move, scroll
            case application, url, file, transformSelection, shortcut, command, inputSource
            case muteInput, connect, disconnect, sequence, ring, panel, status, variable, message, configuration
            case grid, fill, center, half, display, space, moveToSpace
            case window(WindowCommand)
            case level(Level)
            case system(System)
        }

        let id: ID
        let group: Group
        let title: String
        let symbol: String

        static let connect = Kind(.connect, .devices, "Connect", "link")
        static let disconnect = Kind(.disconnect, .devices, "Disconnect", "minus.circle")
        static let sequence = Kind(.sequence, .automation, "Macro", "wand.and.stars")

        init(_ id: ID, _ group: Group, _ title: String, _ symbol: String) { (self.id, self.group, self.title, self.symbol) = (id, group, title, symbol) }
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(for: Self.self, contentType: .binaryPropertyList, encoder: PropertyListEncoder(), decoder: PropertyListDecoder()).visibility(.ownProcess)
    }

    var kind: Kind {
        switch self {
        case .key: Kind(.key, .keys, "Keystroke", "command")
        case .usage: Kind(.usage, .keys, "HID key", "keyboard")
        case .modifiers: Kind(.modifiers, .keys, "Hold modifiers", "arrow.down.right.and.arrow.up.left")
        case .sticky: Kind(.sticky, .keys, "Sticky modifiers", "pin")
        case .capsLockLED: Kind(.capsLockLED, .keys, "Caps Lock light", "capslock")
        case .text: Kind(.text, .keys, "Typed text", "character.cursor.ibeam")
        case .click: Kind(.click, .pointer, "Click", "computermouse")
        case .move: Kind(.move, .pointer, "Move pointer", "cursorarrow.motionlines")
        case .scroll: Kind(.scroll, .pointer, "Scroll", "arrow.up.and.down")
        case .application: Kind(.application, .open, "Application", "app")
        case .url: Kind(.url, .open, "URL", "link")
        case .file: Kind(.file, .open, "File", "doc")
        case .transformSelection: Kind(.transformSelection, .open, "Selection through Shortcut", "text.insert")
        case .shortcut: Kind(.shortcut, .open, "Shortcut", "wand.and.stars")
        case .command: Kind(.command, .open, "Command", "terminal")
        case .window(let command): command.kind
        case .system(let command): command.kind
        case .inputSource: Kind(.inputSource, .system, "Input source", "globe")
        case .level(let level, _): level.kind
        case .muteInput: Kind(.muteInput, .system, "Mute the microphone", "mic.slash")
        case .connect: .connect
        case .disconnect: .disconnect
        case .sequence: .sequence
        case .ring: Kind(.ring, .automation, "Radial menu", "circle.grid.cross")
        case .panel: Kind(.panel, .automation, "Show Panel", "menubar.rectangle")
        case .status: Kind(.status, .automation, "Show status", "rectangle.inset.filled")
        case .variable: Kind(.variable, .automation, "Set a variable", "square.3.layers.3d")
        case .message: Kind(.message, .automation, "Message", "text.bubble")
        case .configuration: Kind(.configuration, .automation, "Select configuration", "switch.2")
        }
    }

    fileprivate static let windows = Dictionary(WindowCommandEntity.catalog.map { ($0.command, $0) }, uniquingKeysWith: { first, _ in first })

    var opposite: Self? {
        switch self {
        case .muteInput, .system(.mute), .window(.system(.fullscreen)): self
        case .window(.system(.minimize)): .window(.system(command: .unminimize))
        case .window(.system(.unminimize)): .window(.system(command: .minimize))
        case .window(let command): command.opposite.map(Self.window)
        case .system(.skipBack): .system(.skipForward)
        case .system(.skipForward): .system(.skipBack)
        case .system(.pause): .system(.resume)
        case .system(.resume): .system(.pause)
        case .connect(let id): .disconnect(id)
        case .disconnect(let id): .connect(id)
        case .capsLockLED(let enabled): .capsLockLED(!enabled)
        case .move(let delta): .move(-delta)
        case .scroll(let delta): .scroll(-delta)
        default: nil
        }
    }

    var identifier: String {
        switch self {
        case .connect(let id): "connect.\(id.uuidString)"
        case .disconnect(let id): "disconnect.\(id.uuidString)"
        case .sequence(let id): "sequence.\(id.uuidString)"
        case .system(let command): command.rawValue
        case .level(let level, _): level.rawValue
        case .window(.system(let command)): command.rawValue
        case .window(.display(.next)): "display.next"
        case .window(.display(.previous)): "display.previous"
        case .window(.display(.direction(let edge))): "display.\(edge.rawValue)"
        case .window(.space(.next)): "space.next"
        case .window(.space(.previous)): "space.previous"
        case .window(.moveToSpace(.next)): "moveToSpace.next"
        case .window(.moveToSpace(.previous)): "moveToSpace.previous"
        case .panel: "panel"
        case .ring: "ring"
        case .status: "status"
        case .muteInput: "muteInput"
        case .window(let command): Self.windows[command]?.id ?? title
        default: title
        }
    }

    var symbol: String { kind.symbol }

    var title: String {
        switch self {
        case .key(let chord): chord.description
        case .usage(let page, let usage): "\(kind.title) \(page)·\(usage)"
        case .modifiers(let flags), .sticky(let flags): "\(kind.title) \(flags.symbols)"
        case .url(let url): url.absoluteString
        case .file(let file): file.lastPathComponent
        case .application(let name, _), .shortcut(let name), .transformSelection(let name), .inputSource(let name), .configuration(let name): name.isEmpty ? kind.title : name
        case .window(.display(.next)), .window(.space(.next)), .window(.moveToSpace(.next)): "\(kind.title) · Next"
        case .window(.display(.previous)), .window(.space(.previous)), .window(.moveToSpace(.previous)): "\(kind.title) · Previous"
        case .window(.display(.direction(let edge))): "\(kind.title) · \(edge.rawValue.capitalized)"
        case .window(.display(.index(let slot))), .window(.space(.index(let slot))), .window(.moveToSpace(.index(let slot))): "\(kind.title) · \(slot)"
        case .window(.place(.grid(let cell))): "\(kind.title) · \(cell.column + 1), \(cell.row + 1) · \(cell.columnSpan) × \(cell.rowSpan)"
        case .window(let command): Self.windows[command]?.title ?? String(localized: command.title)
        case .variable(let name, let value): name.isEmpty ? kind.title : "\(name) = \(value)"
        case .level(let level, let value): "\(level.title) \(value.formatted())%"
        case .capsLockLED(let enabled): "\(kind.title) \(enabled ? "on" : "off")"
        case .move(let delta), .scroll(let delta): "\(kind.title) \(delta.x.formatted()), \(delta.y.formatted())"
        case .click(let button, let count): "\(kind.title) \(button.rawValue + 1) × \(count)"
        default: kind.title
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension ActionValue.System {
    fileprivate var kind: ActionValue.Kind {
        let detail =
            switch self {
            case .missionControl: ("Mission Control", "rectangle.3.group")
            case .expose: ("App Exposé", "rectangle.grid.2x2")
            case .screenshot: ("Screenshot", "camera.viewfinder")
            case .lock: ("Lock screen", "lock")
            case .sleep: ("Sleep", "moon")
            case .mute: ("Mute or unmute audio", "speaker.slash")
            case .pause: ("Pause", "pause")
            case .resume: ("Resume", "play")
            case .skipBack: ("Skip back", "gobackward")
            case .skipForward: ("Skip forward", "goforward")
            }
        return .init(.system(self), .system, detail.0, detail.1)
    }
}

nonisolated extension WindowCommand {
    fileprivate var kind: ActionValue.Kind {
        switch self {
        case .place(.grid): .init(.grid, .windows, "Grid cell", "rectangle.split.2x2")
        case .place(.frame(let action, _)) where action == PlacementPreset.maximize.action: .init(.fill, .windows, "Fill", "rectangle.inset.filled")
        case .place(.frame(let action, _)) where action == PlacementPreset.anchor(anchor: .center).action: .init(.center, .windows, "Center", "rectangle.center.inset.filled")
        case .place(let placement) where Direction.allCases.contains(where: { .half($0) == placement }): .init(.half, .windows, "Half", "rectangle.lefthalf.filled")
        case .display: .init(.display, .windows, "Move to display", "display.2")
        case .space: .init(.space, .windows, "Switch space", "rectangle.split.3x1")
        case .moveToSpace: .init(.moveToSpace, .windows, "Move to space", "rectangle.split.3x1")
        case .system(let command): .init(.window(self), .windows, String(localized: title), command.icon)
        default: .init(.window(self), .windows, ActionValue.windows[self]?.title ?? String(localized: title), "macwindow")
        }
    }
}

nonisolated extension SystemWindowCommand {
    fileprivate var icon: String {
        switch self {
        case .close, .quit: "xmark.rectangle"
        case .minimize, .minimizeOthers: "minus.rectangle"
        case .unminimize: "plus.rectangle"
        case .fullscreen: "arrow.up.left.and.arrow.down.right"
        case .hide: "eye.slash"
        }
    }
}
