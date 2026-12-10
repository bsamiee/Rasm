internal import CoreGraphics
public import Foundation
public import WindowLayout

// --- [SERVICES] ------------------------------------------------------------------------

public struct URLRouter: Equatable, Hashable, Sendable {
    // --- [CONSTANTS]

    private static let fixedRegionCommands: [String: CGRect] = [
        "left-half": WindowPlacement.leftHalf,
        "right-half": WindowPlacement.rightHalf,
        "top-half": WindowPlacement.topHalf,
        "bottom-half": WindowPlacement.bottomHalf,
        "maximize": WindowPlacement.maximize,
        "almost-maximize": WindowPlacement.almostMaximize,
        "left-third": WindowPlacement.leftThird,
        "center-third": WindowPlacement.centerThird,
        "right-third": WindowPlacement.rightThird,
        "left-two-thirds": WindowPlacement.leftTwoThirds,
        "right-two-thirds": WindowPlacement.rightTwoThirds,
        "todo": WindowPlacement.todoSidebar,
        "top-left": WindowPlacement.gridRegion(columns: 2, rows: 2, column: 0, row: 0),
        "top-right": WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 0),
        "bottom-left": WindowPlacement.gridRegion(columns: 2, rows: 2, column: 0, row: 1),
        "bottom-right": WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 1),
    ]

    private static let fixedDirectCommands: [String: WindowCommand] = [
        "center": .place(action: .center(mode: .geometric)),
        "macos-center": .place(action: .center(mode: .macOS)),
        "reasonable-size": .place(action: .reasonableSize),
        "fill": .place(action: .fill(avoiding: [])),
        "maximize-width": .place(action: .maximizeAxis(axis: .horizontal)),
        "maximize-height": .place(action: .maximizeAxis(axis: .vertical)),
        "double-width": .place(action: .doubleAxis(axis: .horizontal)),
        "double-height": .place(action: .doubleAxis(axis: .vertical)),
        "halve-width": .place(action: .halveAxis(axis: .horizontal)),
        "halve-height": .place(action: .halveAxis(axis: .vertical)),
        "undo": .undo,
        "initial": .initial,
        "tile-promote": .tilePromote,
        "tile-toggle-float": .tileToggleFloat,
        "tile-balance": .tileBalance,
        "tile-flatten": .tileFlatten,
        "strip-center": .stripCenter,
        "strip-toggle-tabbed": .stripToggleTabbed,
        "strip-expel": .stripExpel,
    ]

    // --- [PROPERTIES]

    public let scheme: String

    // --- [INITIALIZATION]

    public init(scheme: String) {
        self.scheme = scheme.lowercased()
    }

    // --- [PARSING]

    public func parse(_ rawURL: String) throws(ControlError) -> WindowControlRequest {
        guard let url = URL(string: rawURL) else {
            throw ControlError(subject: rawURL, reason: .invalidURL(rawURL))
        }
        return try parse(url)
    }

    public func parse(_ url: URL) throws(ControlError) -> WindowControlRequest {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ControlError(subject: url.absoluteString, reason: .invalidURL(url.absoluteString))
        }
        guard let actualScheme = components.scheme?.lowercased(), actualScheme == scheme else {
            throw ControlError(
                subject: url.absoluteString,
                reason: .unsupportedScheme(expected: scheme, actual: components.scheme),
            )
        }
        let host = components.host?.lowercased() ?? ""
        let pathSegments = url.pathComponents.filter { segment in segment != "/" && !segment.isEmpty }
        let queryParams = Dictionary(
            (components.queryItems ?? []).compactMap { item in
                item.value.map { value in (item.name.lowercased(), value) }
            },
            uniquingKeysWith: { _, latest in latest },
        )

        if host == "query" {
            let rawKind = pathSegments.first ?? queryParams["kind"] ?? ""
            guard let kind = WindowQueryKind(rawValue: rawKind) else {
                throw ControlError(subject: rawKind, reason: .unknownCommand(rawKind))
            }
            return .query(kind: kind)
        }
        let (actionName, rawTarget): (String, String?) =
            switch host {
                case "execute", "command":
                    switch pathSegments.first {
                        case let action? where !action.isEmpty:
                            (action, queryParams["target"] ?? pathSegments.dropFirst().first)
                        default:
                            throw ControlError(subject: url.absoluteString, reason: .invalidURL(url.absoluteString))
                    }
                case let action where !action.isEmpty:
                    (action, queryParams["target"] ?? pathSegments.first)
                default:
                    throw ControlError(subject: url.absoluteString, reason: .invalidURL(url.absoluteString))
            }
        return .execute(
            command: try resolveCommand(named: actionName, parameters: queryParams),
            target: try resolveTarget(rawTarget),
        )
    }

    public func resolveCommand(
        named name: String,
        parameters: [String: String] = [:],
    ) throws(ControlError) -> WindowCommand {
        let normalized = name.lowercased()
        if let region = Self.fixedRegionCommands[normalized] {
            return .place(action: .region(rect: region))
        }
        if let fixed = Self.fixedDirectCommands[normalized] {
            return fixed
        }
        return switch normalized {
            case "snap-edge":
                .snapEdge(edge: try requireParameter(parameters, key: "edge", decode: Self.decodeEdge))
            case "stash":
                .stash(edge: try requireParameter(parameters, key: "edge", decode: Self.decodeEdge))
            case "unstash":
                .unstash(edge: try requireParameter(parameters, key: "edge", decode: Self.decodeEdge))
            case "zone":
                .zone(index: try requireParameter(parameters, key: "index", decode: Self.parseInt))
            case "zone-span":
                .zoneSpan(
                    start: try requireParameter(parameters, key: "start", decode: Self.parseInt),
                    end: try requireParameter(parameters, key: "end", decode: Self.parseInt),
                )
            case "tile-focus":
                .tileFocus(direction: try requireEnum(parameters, key: "direction"))
            case "tile-swap":
                .tileSwap(direction: try requireEnum(parameters, key: "direction"))
            case "tile-move":
                .tileMove(direction: try requireEnum(parameters, key: "direction"))
            case "tile-layout":
                .tileLayout(style: try requireEnum(parameters, key: "style"))
            case "strip-move":
                .stripMove(offset: try requireParameter(parameters, key: "offset", decode: Self.parseInt))
            case "strip-consume":
                .stripConsume(direction: try requireEnum(parameters, key: "direction"))
            case "strip-resize":
                .stripResize(size: try requireProportionalSize(parameters))
            case "switcher-move":
                .switcherMove(direction: try requireEnum(parameters, key: "direction"))
            case "switcher-action":
                .switcherAction(action: try requireEnum(parameters, key: "action", lowercase: false))
            case "display":
                .display(selector: try requireParameter(parameters, key: "selector", decode: Self.decodeDisplaySelector))
            case "space":
                .space(selector: try requireParameter(parameters, key: "selector", decode: Self.decodeSpaceSelector))
            case "system":
                .system(command: try requireEnum(parameters, key: "command", lowercase: false))
            case "grid":
                try resolveGridCommand(parameters)
            case "move":
                .place(
                    action: .move(
                        delta: CGVector(
                            dx: try requireParameter(parameters, key: "dx", decode: Self.finiteDouble),
                            dy: try requireParameter(parameters, key: "dy", decode: Self.finiteDouble),
                        )
                    )
                )
            case "resize":
                .place(
                    action: .resize(
                        edge: try requireEnum(parameters, key: "edge"),
                        delta: try requireParameter(parameters, key: "delta", decode: Self.finiteDouble),
                        pinThreshold: try parseParameter(parameters, key: "pin", decode: Self.finiteDouble) ?? 0,
                    )
                )
            case "adjust-size":
                .place(
                    action: .adjustSize(
                        axis: try requireEnum(parameters, key: "axis"),
                        delta: try requireParameter(parameters, key: "delta", decode: Self.finiteDouble),
                        pinThreshold: try parseParameter(parameters, key: "pin", decode: Self.finiteDouble) ?? 0,
                    )
                )
            case "scale":
                .place(
                    action: .scaleUniform(
                        factor: try requireParameter(parameters, key: "factor", decode: Self.finiteDouble),
                        minWidth: try parseParameter(parameters, key: "minwidth", decode: Self.finiteDouble) ?? 0,
                        minHeight: try parseParameter(parameters, key: "minheight", decode: Self.finiteDouble) ?? 0,
                    )
                )
            case "sized":
                .place(
                    action: .sized(
                        width: try requireParameter(parameters, key: "width", decode: Self.finiteDouble),
                        height: try requireParameter(parameters, key: "height", decode: Self.finiteDouble),
                        anchor: try parseParameter(parameters, key: "anchor") { raw in CustomAnchor(rawValue: raw) } ?? .center,
                    )
                )
            default:
                throw ControlError(subject: name, reason: .unknownCommand(name))
        }
    }

    public func resolveTarget(_ rawTarget: String?) throws(ControlError) -> WindowTarget {
        guard let rawTarget, !rawTarget.isEmpty else { return .focused }
        let parts = rawTarget.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let prefix = parts[0].lowercased()
        let payload = parts.count == 2 ? String(parts[1]) : nil

        return switch (prefix, payload) {
            case ("focused", nil):
                .focused
            case ("frontmost", nil):
                .frontmost
            case ("window", let rawID?):
                switch CGWindowID(rawID) {
                    case let id?: .window(id: id)
                    case nil: throw ControlError(subject: rawTarget, reason: .unknownTarget(rawTarget))
                }
            case ("app", let bundleID?) where !bundleID.isEmpty:
                .application(bundleID: bundleID)
            case ("cursor", let rawCoords?):
                try parseCursorTarget(rawCoords, rawTarget: rawTarget)
            default:
                throw ControlError(subject: rawTarget, reason: .unknownTarget(rawTarget))
        }
    }

    // --- [PARAMETER_DECODING]

    private func parseCursorTarget(_ rawCoords: String, rawTarget: String) throws(ControlError) -> WindowTarget {
        let coords = rawCoords.split(separator: ",")
        guard coords.count == 2, let x = Double(coords[0]), let y = Double(coords[1]), x.isFinite, y.isFinite else {
            throw ControlError(subject: rawTarget, reason: .unknownTarget(rawTarget))
        }
        return .underCursor(point: CGPoint(x: x, y: y))
    }

    private func parseParameter<Value>(
        _ params: [String: String],
        key: String,
        decode: (String) -> Value?,
    ) throws(ControlError) -> Value? {
        guard let raw = params[key], !raw.isEmpty else { return nil }
        guard let decoded = decode(raw) else {
            throw ControlError(subject: key, reason: .invalidQueryParameter(name: key, value: raw))
        }
        return decoded
    }

    private func requireParameter<Value>(
        _ params: [String: String],
        key: String,
        decode: (String) -> Value?,
    ) throws(ControlError) -> Value {
        guard let decoded = try parseParameter(params, key: key, decode: decode) else {
            throw ControlError(subject: key, reason: .missingQueryParameter(key))
        }
        return decoded
    }

    private func requireEnum<Value: RawRepresentable>(
        _ params: [String: String],
        key: String,
        lowercase: Bool = true,
        as _: Value.Type = Value.self,
    ) throws(ControlError) -> Value where Value.RawValue == String {
        try requireParameter(params, key: key) { raw in
            Value(rawValue: lowercase ? raw.lowercased() : raw)
        }
    }

    private func requireProportionalSize(_ params: [String: String]) throws(ControlError) -> ProportionalSize {
        if let ratio = try parseParameter(params, key: "ratio", decode: Self.finiteDouble) {
            return .fraction(ratio: ratio)
        }
        if let points = try parseParameter(params, key: "points", decode: Self.finiteDouble) {
            return .points(value: points)
        }
        guard params["mode"]?.lowercased() == "fill" else {
            throw ControlError(subject: "ratio", reason: .missingQueryParameter("ratio"))
        }
        return .fillRemaining
    }

    private func resolveGridCommand(_ params: [String: String]) throws(ControlError) -> WindowCommand {
        let region = WindowPlacement.gridRegion(
            columns: try requireParameter(params, key: "columns", decode: Self.parseInt),
            rows: try requireParameter(params, key: "rows", decode: Self.parseInt),
            column: try requireParameter(params, key: "column", decode: Self.parseInt),
            row: try requireParameter(params, key: "row", decode: Self.parseInt),
            columnSpan: try parseParameter(params, key: "columnspan", decode: Self.parseInt) ?? 1,
            rowSpan: try parseParameter(params, key: "rowspan", decode: Self.parseInt) ?? 1,
        )
        return .place(action: .region(rect: region))
    }

    private static func parseInt(_ raw: String) -> Int? {
        Int(raw)
    }

    private static func finiteDouble(_ raw: String) -> Double? {
        Double(raw).flatMap { value in value.isFinite ? value : nil }
    }

    private static func decodeEdge(_ raw: String) -> LayoutEdge? {
        switch raw.lowercased() {
            case "left", "minx": .minX
            case "right", "maxx": .maxX
            case "top", "up", "miny": .minY
            case "bottom", "down", "maxy": .maxY
            default: nil
        }
    }

    private static func decodeDisplaySelector(_ raw: String) -> DisplaySelector? {
        let lower = raw.lowercased()
        return switch (lower, DisplayDirection(rawValue: lower), Int(lower)) {
            case ("next", _, _): .next
            case ("previous", _, _): .previous
            case (_, let direction?, _): .direction(direction: direction)
            case (_, nil, let slot?) where (1...9).contains(slot): .index(slot: slot)
            default: nil
        }
    }

    private static func decodeSpaceSelector(_ raw: String) -> SpaceSelector? {
        let lower = raw.lowercased()
        return switch (lower, Int(lower)) {
            case ("next", _): .next
            case ("previous", _): .previous
            case (_, let slot?) where (1...16).contains(slot): .index(slot: slot)
            default: nil
        }
    }
}
