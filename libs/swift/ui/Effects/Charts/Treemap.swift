internal import ChartsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct TreemapTile: Equatable, Sendable {
    public var across: ClosedRange<Float>
    public var up: ClosedRange<Float>
    public var color: SIMD4<Float>
    public var children: [Self] = []
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BarLayer {
    public init(_ tiles: [TreemapTile], rising height: Float = 0.5, attenuation: Float = 0.75, light: Cushions = Cushions([]), on device: any MTLDevice) throws(RenderingError) {
        let raised = Array(
            sequence(state: Array(tiles.reversed().lazy.map { tile in (tile: tile, cushion: chart_cushion(), height: height) })) { pending in
                pending.popLast().map { tile, parent, height in
                    let interval = chart_interval(low: SIMD2(tile.across.lowerBound, tile.up.lowerBound), high: SIMD2(tile.across.upperBound, tile.up.upperBound))
                    let isRaised = tile.across.lowerBound < tile.across.upperBound && tile.up.lowerBound < tile.up.upperBound && height > 0
                    let cushion = isRaised ? parent.raised(over: interval, by: height) : parent
                    pending.append(contentsOf: tile.children.reversed().lazy.map { child in (tile: child, cushion: cushion, height: height * attenuation) })
                    return (tile: tile, cushion: cushion)
                }
            })
        func column(_ value: (TreemapTile) -> Float) throws(RenderingError) -> ChartColumn { try ChartColumn(raised.map { row in value(row.tile) }, on: device) }
        let rows = try Rows(
            across: (low: column { tile in tile.across.lowerBound }, high: column { tile in tile.across.upperBound }),
            up: (low: column { tile in tile.up.lowerBound }, high: column { tile in tile.up.upperBound }), color: .colors(.rows, of: raised.map(\.tile.color)))
        self.init(rows, cushions: height > 0 ? Cushions(raised.map(\.cushion), light: light.light, ambient: light.ambient) : nil)
    }
}
