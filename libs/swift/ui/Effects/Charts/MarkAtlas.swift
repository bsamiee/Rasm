public import ChartsLayout
internal import CoreGraphics
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import Vector

// --- [TYPES] ---------------------------------------------------------------------------

public struct MarkAtlas: Equatable, Sendable {
    public let shapes: [chart_shape]
    let texture: any MTLTexture
    private let paths: [Path]

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.texture === rhs.texture }

    public static func build(_ paths: [Path], tile: SIMD2<UInt16>, columns: UInt16, distanceRange: Float, on device: any MTLDevice) throws(RenderingError) -> (atlas: Self, pass: Pass) {
        let drawings = paths.map { path in
            VectorSegment.contours(of: path.cgPath.normalized(using: .winding), transform: CGAffineTransform(scaleX: 1, y: -1), closingOpenSubpaths: true)
        }
        let (atlas, pass) = try GlyphAtlas.build(drawings.map { GlyphOutline(contours: $0) }, tile: tile, columns: columns, distanceRange: distanceRange, on: device)
        let shapes = try drawings.enumerated().map { index, drawing throws(RenderingError) in
            let frame = atlas.frames[index]
            let scale = Double(tile.x) / frame.width
            let area = Self.area(of: drawing) * scale * scale
            try RenderingError.require(area.isFinite && area > 0, .parameters)
            let left = Float(index % atlas.columns) * Float(tile.x)
            let top = Float(index / atlas.columns) * Float(tile.y)
            return chart_shape(corners: 0, inset: 0, roundness: 0, arm: 0, aspect: 1, turn: 0, tile: SIMD4(left, top, Float(tile.x), Float(tile.y)), ink: Float(area))
        }
        let centered = zip(paths, atlas.frames).map { path, frame in
            let scale = CGFloat(tile.x) / frame.width
            return path.applying(CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: -frame.midX * scale, ty: frame.midY * scale))
        }
        return (Self(shapes: shapes, texture: atlas.texture, paths: centered), pass)
    }

    private static func area(of drawing: [[VectorSegment]]) -> Double {
        func cross(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Double { Double(a.x) * Double(b.y) - Double(a.y) * Double(b.x) }
        let arcs = drawing.joined().flatMap { segment in segment.quadratics(within: 0.001) }
        let signed = arcs.reduce(0.0) { sum, arc in
            let sides = cross(arc.p0, arc.p1) + cross(arc.p1, arc.p2)
            return sum + (2 * sides + cross(arc.p0, arc.p2)) / 6
        }
        return abs(signed)
    }

    func distance(to shape: chart_shape, at offset: CGPoint, radius: Double, turn: Double, outline: Double, reach: Double) -> Double? {
        let tile = shape.tile
        let columns = Double(texture.width) / Double(tile.z)
        let index = Int(exactly: (Double(tile.y / tile.w) * columns + Double(tile.x / tile.z)).rounded()) ?? -1
        let unit = radius * (Double.pi / Double(shape.ink)).squareRoot()
        let stretch = Double(shape.aspect).squareRoot()
        let rotation = CGAffineTransform(rotationAngle: -turn - Double(shape.turn))
        let at = offset.applying(rotation)
        let room = 0.5 * outline + reach
        let width = Double(tile.z) * unit / stretch
        let height = Double(tile.w) * unit * stretch
        let near = paths.indices.contains(index) && abs(at.x) <= width / 2 + room && abs(at.y) <= height / 2 + room
        func measured() -> Double? {
            let path = paths[index].applying(CGAffineTransform(scaleX: unit / stretch, y: unit * stretch))
            func meets(_ distance: Double) -> Bool {
                path.strokedPath(StrokeStyle(lineWidth: outline + 2 * distance, lineJoin: .round)).contains(at)
            }
            func nearest() -> Double {
                let bounds = (0..<10).reduce(0.0...reach) { range, _ in
                    let middle = (range.lowerBound + range.upperBound) / 2
                    return meets(middle) ? range.lowerBound...middle : middle...range.upperBound
                }
                return bounds.upperBound
            }
            return path.contains(at) || (outline > 0 && meets(0)) ? 0 : reach > 0 && meets(reach) ? nearest() : nil
        }
        return near ? measured() : nil
    }
}
