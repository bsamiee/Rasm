internal import AppKit
public import DeveloperToolsSupport
public import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct SystemSymbol: Hashable, Sendable {
    private static let known = Mutex<Set<String>>([])

    public let name: String
    public let variableValue: Double?
    public let fallback: ImageResource?

    public init(_ name: String, variableValue: Double? = nil, fallback: ImageResource? = nil) {
        self.name = name
        self.variableValue = variableValue.map { min(max(0, $0), 1) }
        self.fallback = fallback
    }

    public var spokenName: String? { image?.accessibilityDescription }

    public var isAvailable: Bool {
        Self.known.withLock { $0.contains(name) } || NSImage(systemSymbolName: name, accessibilityDescription: nil).map { _ in Self.known.withLock { $0.insert(name) } } != nil
    }

    var image: NSImage? {
        variableValue.flatMap { NSImage(systemSymbolName: name, variableValue: $0, accessibilityDescription: nil) } ?? NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }

    var resolved: Artwork { isAvailable ? .symbol(self) : fallback.map { .image(Image($0)) } ?? .symbol(Self("questionmark.square.dashed")) }
}

public enum Artwork: Equatable, Sendable {
    case symbol(SystemSymbol)
    case image(Image)
}

extension Artwork: View {
    public var body: some View {
        switch self {
        case .symbol(let symbol): Image(systemName: symbol.name, variableValue: symbol.variableValue)
        case .image(let image): image
        }
    }
}
