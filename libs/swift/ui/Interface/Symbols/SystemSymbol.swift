internal import AppKit
private import Containers
public import DeveloperToolsSupport
public import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct SystemSymbol: Hashable, Sendable {
    private static let availability = Mutex(BoundedCache<String, Bool>(capacity: 512))

    public static var availabilityCacheCapacity: Int {
        get { availability.withLock { $0.capacity ?? .max } }
        set { availability.withLock { $0.capacity = newValue } }
    }

    public let name: String
    public let variableValue: Double?
    public let fallback: ImageResource?
    public let missing: String

    public init(_ name: String, variableValue: Double? = nil, fallback: ImageResource? = nil, missing: String = "questionmark.square.dashed") {
        self.name = name
        self.variableValue = variableValue.flatMap(\.unitFraction)
        self.fallback = fallback
        self.missing = missing
    }

    public var spokenName: String? { image?.accessibilityDescription }
    public var isAvailable: Bool { Self.availability.value(forKey: name) { NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil } }

    var image: NSImage? { variableImage ?? NSImage(systemSymbolName: name, accessibilityDescription: nil) }

    var resolved: ResolvedArtwork {
        switch variableImage {
        case .some: .symbol(Image(systemName: name, variableValue: variableValue))
        case nil where isAvailable: .symbol(Image(systemName: name))
        case nil: fallback.map { .raster(Image($0)) } ?? .missing(missing)
        }
    }

    private var variableImage: NSImage? { variableValue.flatMap { value in NSImage(systemSymbolName: name, variableValue: value, accessibilityDescription: nil) } }
}

enum ResolvedArtwork {
    case symbol(Image)
    case raster(Image)
    case missing(String)

    var image: Image {
        switch self {
        case .symbol(let image), .raster(let image): image
        case .missing(let name): Image(systemName: name)
        }
    }

    @MainActor @ContentBuilder func view(font: Font, side: CGFloat, missing: SystemSymbol?) -> some View {
        switch self {
        case .symbol(let image): image.font(font)
        case .missing: (missing?.resolved.image ?? image).font(font)
        case .raster(let image): image.resizable().scaledToFit().frame(width: side, height: side)
        }
    }
}

public enum Artwork: Equatable, Sendable {
    case symbol(SystemSymbol)
    case image(Image)

    var resolved: ResolvedArtwork {
        switch self {
        case .symbol(let symbol): symbol.resolved
        case .image(let image): .raster(image)
        }
    }
}

extension Artwork: View { public var body: some View { resolved.image } }
