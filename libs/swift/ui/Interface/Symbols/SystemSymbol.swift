internal import AppKit
private import Containers
public import DeveloperToolsSupport
public import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct SystemSymbol: Hashable, Sendable {
    private static let availability = Mutex(BoundedCache<String, Bool>(capacity: 512))

    public let name: String
    public let variableValue: Double?
    public let fallback: ImageResource?

    public init(_ name: String, variableValue: Double? = nil, fallback: ImageResource? = nil) {
        self.name = name
        self.variableValue = variableValue.flatMap { $0.isFinite ? min(max(0, $0), 1) : nil }
        self.fallback = fallback
    }

    public var spokenName: String? { image?.accessibilityDescription }

    public var isAvailable: Bool { Self.availability.value(forKey: name) { NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil } }

    private var variableImage: NSImage? { variableValue.flatMap { value in NSImage(systemSymbolName: name, variableValue: value, accessibilityDescription: nil) } }

    var image: NSImage? { variableImage ?? (isAvailable ? NSImage(systemSymbolName: name, accessibilityDescription: nil) : nil) }

    var resolved: (image: Image, isSymbol: Bool) {
        switch variableImage {
        case .some: (Image(systemName: name, variableValue: variableValue), true)
        case nil where isAvailable: (Image(systemName: name), true)
        case nil: fallback.map { (Image($0), false) } ?? (Image(systemName: "questionmark.square.dashed"), true)
        }
    }
}

public enum Artwork: Equatable, Sendable {
    case symbol(SystemSymbol)
    case image(Image)

    var resolved: (image: Image, isSymbol: Bool) {
        switch self {
        case .symbol(let symbol): symbol.resolved
        case .image(let image): (image, false)
        }
    }
}

extension Artwork: View { public var body: some View { resolved.image } }
