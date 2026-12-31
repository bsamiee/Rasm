internal import Containers
internal import Darwin
internal import EffectsLayout
internal import Encoding
public import Foundation
internal import Imaging
internal import Interface
internal import MemberwiseInit
internal import ParametersLayout
internal import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Lightning: DrawnEffect {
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
    public var coreColor: EffectColor = .white
    public var glowColor: EffectColor = .light(SIMD4(0.1, 0.24, 1, 1))
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { flashesPerSecond > 0 ? .clock : [] }
    public var authoredColors: [EffectColor] { [coreColor, glowColor] }
    public var withoutFlashes: Self { with { bolt in bolt.flashesPerSecond = 0 } }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let counts = [
            field_branch_bends.refusals(of: Double(depth), at: \.depth), effect_lightning_channel.refusals(of: Double(branches), at: \.forks),
            effect_lightning_flash.refusals(of: Double(strokes), at: \.strokes)
        ]
        return counts.joined().first.map { refusal in EffectDraw.unchanged.refused(by: .refused(refusal)) } ?? lightning(in: frame)
    }

    private func lightning(in frame: EffectFrame) -> EffectDraw {
        let (block, refusals) = block(in: frame.bounds.size, at: frame.context.time)
        let colors = authoredColors.map { color in color.resolved(in: frame.context) }
        let head = MemoryLayout<effect_lightning_drawing>.size
        return switch block.count {
        case ..<head: EffectDraw.unchanged.refused(by: .refused(.init(.unfit, at: "way", stating: "No lightning runs along these stations. Each names a parent before it, and the way has a length")))
        case _:
            EffectDraw(
                block.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: effect_lightning_drawing.self) }, payload: RecordRows(bytes: Data(block.dropFirst(head))), palette: colors,
                refusals: refusals)
        }
    }

    private func block(in size: CGSize, at time: Double) -> (bytes: [UInt8], refusals: [RenderingError.Refusal]) {
        let extent = SIMD2(Float(size.width), Float(size.height))
        let side = min(extent.x, extent.y)
        let rate = max(0, flashesPerSecond)
        let turn = rate * time
        let clock = turn.isFinite ? turn : 0
        let event = floor(clock)
        func station(_ place: UnitPoint, parent: UInt32) -> field_branch_station {
            let point = packed_float3(x: Float(place.x) * extent.x, y: Float(place.y) * extent.y, z: 0)
            return field_branch_station(position: point, radius: 0, distance: 0, arrival: 0, parent: parent, order: 0)
        }
        let way = way.isEmpty ? [station(start, parent: 0), station(end, parent: 1)] : way
        let bends = field_branch_bends(
            displacement: jitter, roughness: roughness, depth: UInt32(depth), drift: 0, facing: packed_float3(x: 0, y: 0, z: 1),
            seed: .init(seed: seed, draw: UInt32(truncatingIfNeeded: Int64(exactly: event) ?? .max), stream: "lightning"))
        let white = packed_float3(x: 1, y: 1, z: 1)
        var bolt = unsafe effect_lightning()
        unsafe bolt.channel = effect_lightning_channel(
            width: thickness * side, unevenness: unevenness, taper: taper, forks: UInt32(branches), chance: branchChance, fork_length: branchReach, spread: Float(spread.radians), speed: 0,
            bends: bends)
        unsafe bolt.flash = effect_lightning_flash(
            strokes: UInt32(strokes), pause: Float(pause), variety: variety, decay: Float(decay), repeat: restrike, afterglow: afterglow, cooling: Float(cooling), leader: leader, forks: branchLight)
        unsafe bolt.gas = effect_lightning_gas(core: white, halo: white, cooling: white)
        unsafe bolt.light = exp2(radiance)
        unsafe bolt.glow = glowStops.map(exp2) ?? 0
        unsafe bolt.air = glowReach * side / max(0.01, glowFalloff)
        unsafe bolt.brightening = sceneFlash
        unsafe bolt.seconds = rate > 0 ? Float((clock - event) / rate) : 0
        unsafe bolt.shutter = rate > 0 ? Float(exposure) : 0
        unsafe bolt.way_count = way.count
        let refusals = unsafe bolt.refusals
        unsafe bolt = bolt.held
        let bytes = way.withUnsafeBufferPointer { places in
            unsafe bolt.way = places.baseAddress
            let size = unsafe effect_lightning_write(&bolt, nil, 0)
            return unsafe [UInt8](unsafeUninitializedCapacity: size) { bytes, count in
                let written = unsafe effect_lightning_write(&bolt, bytes.baseAddress, size)
                count = written == size ? size : 0
            }
        }
        return (bytes, refusals)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Lightning { public static var branchyLightning: Self { Self(jitter: 0.12, roughness: 0.6, branches: 15, branchChance: 0.65, spread: .radians(0.74)) } }
