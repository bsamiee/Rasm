internal import Algorithms
import AppKit
public import CoreGraphics
public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public nonisolated struct EditableGradient: Codable, Hashable, Sendable {
    // --- [STOP]

    public struct Stop: Identifiable, Codable, Hashable, Sendable {
        // --- [VALUES]

        public fileprivate(set) var id: UUID
        public var color: CGColor
        public var location: CGFloat {
            didSet { location = Self.normalized(location) }
        }

        public init(color: CGColor, location: CGFloat, id: UUID = UUID()) {
            self.id = id
            self.color = color
            self.location = Self.normalized(location)
        }

        fileprivate static func normalized(_ location: CGFloat) -> CGFloat {
            location.isNaN ? 0 : min(1, max(0, location))
        }

        // --- [PERSISTENCE]

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                color: values.decode(CGColor.self, forKey: .color),
                location: values.decode(CGFloat.self, forKey: .location),
                id: values.decode(UUID.self, forKey: .id),
            )
        }
    }

    // --- [VALUES]

    public private(set) var stops: [Stop]

    public var angle: Double {
        didSet { angle = Self.normalizedAngle(angle) }
    }

    public init(stops: [Stop] = [], angle: Double = 90) {
        self.stops = stops.lazy.uniqued(on: \.id).sorted { left, right in left.location < right.location }
        self.angle = Self.normalizedAngle(angle)
    }

    public subscript(id id: Stop.ID) -> Stop? {
        get { stops.first { stop in stop.id == id } }
        set {
            let index = stops.firstIndex { stop in stop.id == id }
            guard var stop = newValue else {
                if let index { stops.remove(at: index) }
                return
            }
            stop.id = id
            if let index,
                index == stops.startIndex || stops[index - 1].location <= stop.location,
                index + 1 == stops.endIndex || stop.location <= stops[index + 1].location
            {
                if stops[index] != stop { stops[index] = stop }
                return
            }
            let movedRight = index.map { stops.remove(at: $0).location < stop.location } ?? false
            let insertion = stops.partitioningIndex { neighbor in movedRight ? neighbor.location >= stop.location : neighbor.location > stop.location }
            stops.insert(stop, at: insertion)
        }
    }

    private static func normalizedAngle(_ angle: Double) -> Double {
        guard angle.isFinite else { return 90 }
        let turn = angle.truncatingRemainder(dividingBy: 360)
        return turn < 0 ? turn + 360 : turn
    }

    // --- [PERSISTENCE]

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            stops: try values.decode([Stop].self, forKey: .stops),
            angle: try values.decodeIfPresent(Double.self, forKey: .angle) ?? 90,
        )
    }

    // --- [SAMPLING]

    private static let workingSpace = CGColorSpace(name: CGColorSpace.extendedDisplayP3)

    @MainActor
    public func color(at location: CGFloat, using colorSpace: CGColorSpace? = nil) -> CGColor? {
        appKitGradient(in: colorSpace)?.interpolatedColor(atLocation: Stop.normalized(location)).cgColor
    }

    @MainActor
    public func approximateAverageColor(
        using colorSpace: CGColorSpace? = nil,
        ignoreAlpha: Bool = false,
    ) -> CGColor? {
        guard let gradient = appKitGradient(in: colorSpace),
            let space = gradient.colorSpace.cgColorSpace
        else { return nil }
        let stopCount = gradient.numberOfColorStops
        var average = Array(repeating: CGFloat.zero, count: space.numberOfComponents + 1)
        var start: CGFloat = 0
        for index in 0...stopCount {
            var end: CGFloat = 1
            if index < stopCount { unsafe gradient.getColor(nil, location: &end, at: index) }
            guard start < end else { continue }
            let width = end - start
            let color = gradient.interpolatedColor(atLocation: start + width / 2).cgColor
            guard let components = color.components, components.count == average.count else { return nil }
            for channel in average.indices {
                average[channel] = average[channel].addingProduct(components[channel], width)
            }
            start = end
        }
        if ignoreAlpha { average[space.numberOfComponents] = 1 }
        return unsafe CGColor(colorSpace: space, components: average)
    }

    // --- [RENDERING]

    @MainActor
    public func preview(using colorSpace: CGColorSpace? = nil, horizontal: Bool = false) -> some View {
        let gradient = appKitGradient(in: colorSpace)
        return Canvas { context, size in
            guard let gradient else { return }
            context.withCGContext { graphics in
                draw(gradient, in: CGRect(origin: .zero, size: size), context: graphics, horizontal: horizontal, flipped: true)
            }
        }
    }

    @MainActor
    public func draw(
        in rect: CGRect,
        context: CGContext,
        using colorSpace: CGColorSpace? = nil,
        horizontal: Bool = false,
        flipped: Bool = false,
    ) {
        guard let gradient = appKitGradient(in: colorSpace) else { return }
        draw(gradient, in: rect, context: context, horizontal: horizontal, flipped: flipped)
    }

    @MainActor
    private func appKitGradient(in colorSpace: CGColorSpace?) -> NSGradient? {
        guard let colorSpace = (colorSpace ?? Self.workingSpace).flatMap(NSColorSpace.init(cgColorSpace:)),
            !stops.isEmpty
        else { return nil }
        var colors: [NSColor] = []
        var locations: [CGFloat] = []
        colors.reserveCapacity(stops.count)
        locations.reserveCapacity(stops.count)
        for stop in stops {
            if let color = NSColor(cgColor: stop.color)?.usingColorSpace(colorSpace) {
                colors.append(color)
                locations.append(stop.location)
            }
        }
        guard let first = colors.first else { return nil }
        if colors.count == 1 {
            return unsafe NSGradient(colors: [first, first], atLocations: nil, colorSpace: colorSpace)
        }
        return unsafe NSGradient(colors: colors, atLocations: locations, colorSpace: colorSpace)
    }

    @MainActor
    private func draw(_ gradient: NSGradient, in rect: CGRect, context: CGContext, horizontal: Bool, flipped: Bool) {
        let rect = rect.standardized
        guard !rect.isEmpty, !rect.isInfinite,
            rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite
        else { return }
        let previous = NSGraphicsContext.current
        context.saveGState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        defer {
            NSGraphicsContext.current = previous
            context.restoreGState()
        }
        let drawingAngle = horizontal ? 0 : (flipped ? 90 - angle : angle - 90)
        gradient.draw(in: rect, angle: drawingAngle)
    }
}
