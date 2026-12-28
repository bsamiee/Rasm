internal import Darwin
internal import EffectsLayout
public import Foundation
internal import Imaging
internal import Interface
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Lightning: DrawnEffect {
    public var start: UnitPoint = UnitPoint(x: 0.5, y: 0)
    public var end: UnitPoint = UnitPoint(x: 0.5, y: 1)
    public var way: [field_branch_station] = []
    public var thickness: Float = 0.00085
    public var unevenness: Float = 0.22
    public var jitter: Float = 0.15
    public var roughness: Float = 0.5
    public var depth: Int = 6
    public var branches: Int = 16
    public var branchChance: Float = 0.68
    public var branchReach: Float = 0.46
    public var branchLight: Float = 0.6
    public var spread: Angle = .radians(0.7)
    public var taper: Float = 0.48
    public var flashesPerSecond: Double = 1
    public var strokes: Int = 3
    public var pause: TimeInterval = 0.057
    public var variety: Float = 0.5
    public var decay: TimeInterval = 0.04
    public var restrike: Float = 0.7
    public var leader: Float = 0
    public var afterglow: Float = 0.1
    public var cooling: TimeInterval = 0.15
    public var exposure: TimeInterval = 1.0 / 60
    public var glowReach: Float = 0.045
    public var glowStops: Float? = -1.7
    public var glowFalloff: Float = 1
    public var radiance: Float = 2.4
    public var sceneFlash: Float = 0
    public var coreColor: Color? = .white
    public var glowColor: Color? = Color(.sRGBLinear, red: 0.1, green: 0.24, blue: 1)
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { flashesPerSecond > 0 ? .clock : [] }
    public var authoredColors: Set<Color> { Set([coreColor, glowColor].compactMap(\.self)) }
    public var withoutFlashes: Self { with { bolt in bolt.flashesPerSecond = 0 } }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let block = block(in: frame.bounds.size, at: frame.context.time)
        let colors = [frame.context.resolveColor(coreColor, fallback: \.primaryInk), frame.context.resolveColor(glowColor, fallback: \.accent)]
        let head = MemoryLayout<effect_lightning_drawing>.size
        return block.count < head
            ? .unchanged
            : EffectDraw(
                block.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: effect_lightning_drawing.self) }, payload: Data(block.dropFirst(head)), colors: colors)
    }

    private func block(in size: CGSize, at time: Double) -> [UInt8] {
        let extent = SIMD2(Float(size.width), Float(size.height))
        let side = min(extent.x, extent.y)
        let rate = max(0, flashesPerSecond)
        let turn = rate * time
        let clock = turn.isFinite ? turn : 0
        let event = floor(clock)
        let thrown = zip([start, end], UInt32(0)...).map { place, parent in
            field_branch_station(position: packed_float3(x: Float(place.x) * extent.x, y: Float(place.y) * extent.y, z: 0), radius: 0, distance: 0, arrival: 0, parent: parent, order: 0)
        }
        let way = way.isEmpty ? thrown : way
        let bends = field_branch_bends(
            displacement: max(0, jitter), roughness: min(max(roughness, 0), 1), depth: UInt32(min(max(depth, 0), 12)), drift: 0, facing: packed_float3(x: 0, y: 0, z: 1),
            seed: .init(seed: seed, draw: UInt32(truncatingIfNeeded: Int64(exactly: event) ?? .max), stream: "lightning"))
        let white = packed_float3(x: 1, y: 1, z: 1)
        var bolt = effect_lightning()
        bolt.channel = effect_lightning_channel(
            width: max(0, thickness) * side, unevenness: min(max(unevenness, 0), 1), taper: min(max(taper, 0), 1), forks: UInt32(min(max(branches, 0), Int(effect_lightning_fork_limit))),
            chance: min(max(branchChance, 0), 1), fork_length: max(0, branchReach), spread: Float(spread.radians), speed: 0, bends: bends)
        bolt.flash = effect_lightning_flash(
            strokes: UInt32(min(max(strokes, 1), Int(effect_lightning_stroke_limit))), pause: max(0, Float(pause)), variety: max(0, variety), decay: max(0, Float(decay)), repeat: max(0, restrike),
            afterglow: max(0, afterglow), cooling: max(0, Float(cooling)), leader: max(0, leader), forks: max(0, branchLight))
        bolt.gas = effect_lightning_gas(core: white, halo: white, cooling: white)
        bolt.light = exp2(min(max(radiance, -24), 24))
        bolt.glow = glowStops.map { stops in exp2(min(max(stops, -24), 24)) } ?? 0
        bolt.air = max(0, glowReach) * side / max(0.01, glowFalloff)
        bolt.brightening = min(max(sceneFlash, -24), 24)
        bolt.seconds = rate > 0 ? Float((clock - event) / rate) : 0
        bolt.shutter = rate > 0 ? max(0, Float(exposure)) : 0
        bolt.way_count = way.count
        return way.withUnsafeBufferPointer { places in
            unsafe bolt.way = places.baseAddress
            return unsafe [UInt8](unsafeUninitializedCapacity: effect_lightning_write(&bolt, nil, 0)) { bytes, count in
                count = unsafe effect_lightning_write(&bolt, bytes.baseAddress, bytes.count)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Lightning {
    public static var branchyLightning: Self { Self(jitter: 0.12, roughness: 0.6, branches: 15, branchChance: 0.65, spread: .radians(0.74)) }
}
