internal import Algorithms
internal import Concurrency
internal import Imaging
internal import MaterialsLayout
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

struct TexelBand: RandomAccessCollection, Sendable {
    let uniform: material_texel
    let planes: [(components: [Int], samples: [SIMD4<Float>])]
    let endIndex: Int

    var startIndex: Int { 0 }

    subscript(position: Int) -> material_texel {
        planes.reduce(into: uniform) { texel, plane in plane.components.enumerated().forEach { lane, component in texel[component] = plane.samples[position][lane] } }
    }

    func values(of channel: MaterialLibrary.Channel) -> [SIMD4<Float>] {
        let sources = channel.components.enumerated().flatMap { place, component in
            planes.compactMap { plane in plane.components.firstIndex(of: component).map { lane in (place: place, lane: lane, samples: plane.samples) } }
        }
        let usual = channel.components.enumerated().reduce(into: SIMD4<Float>.zero) { held, row in held[row.offset] = uniform[row.element] }
        return indices.map { texel in sources.reduce(into: usual) { held, source in held[source.place] = source.samples[texel][source.lane] } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension material_texel {
    var isCovered: Bool { coverage > 0 }

    subscript(component: Int) -> Float {
        get { withUnsafeBytes(of: self) { bytes in unsafe bytes.load(fromByteOffset: component * MemoryLayout<Float>.stride, as: Float.self) } }
        set { withUnsafeMutableBytes(of: &self) { bytes in unsafe bytes.storeBytes(of: newValue, toByteOffset: component * MemoryLayout<Float>.stride, as: Float.self) } }
    }
}

extension material_lane { fileprivate var component: Int { Int(property.rawValue) + Int(lane) } }

extension MaterialLibrary {
    func values(_ property: material_property, of texel: material_texel) -> SIMD4<Float> {
        var value = SIMD4<Float>.zero
        withUnsafePointer(to: texel) { texel in unsafe runtime.texel_value(texel, property, &value) }
        return value
    }
}

extension MaterialBake {
    func scan<Part: Sendable>(
        _ rows: UInt64, within found: MaterialFindings, isWhole: Bool = false, writing bytes: Int = 0, reporting report: (@Sendable (Double) -> Void)? = nil,
        _ read: @escaping @Sendable (Slice<TexelBand>) -> Part, take: ([Part]) async throws(RenderingError) -> Bool
    ) async throws(RenderingError) {
        let lanes = found.lanes(in: rows)
        let (width, height) = lanes.isEmpty && !isWhole ? (1, 1) : (domain.width, domain.height)
        let step = max(1, (1 << 16) / width) * width
        var rest = (0..<height).chunks(ofCount: linesAtOnce(reading: lanes, writing: bytes))[...]
        func advance() async throws(RenderingError) -> Bool {
            switch rest.popFirst() {
            case nil: return false
            case let lines?:
                let band = try await band(lines, of: lanes, across: width, within: found)
                let isSettled = try await take(band.chunks(ofCount: step).concurrentMap { texels in read(texels) })
                report?(Double(lines.upperBound) / Double(height))
                return !isSettled
            }
        }
        while try await advance() {}
    }

    func band(_ lines: Range<Int>, of lanes: [material_lane], across width: Int, within found: MaterialFindings) async throws(RenderingError) -> TexelBand {
        let planes = try lanes.chunks(ofCount: SIMD4<Float>.scalarCount).map { lanes throws(RenderingError) in (lanes: Array(lanes), texture: try texture(of: lines)) }
        switch planes.count {
        case 0: ()
        default: try await written(Window(planes: planes.map { plane in Plane(.each(plane.lanes), into: plane.texture) }, first: .init(x: 0, y: UInt32(lines.lowerBound))))
        }
        let held = try planes.map { plane throws(RenderingError) in (components: plane.lanes.map(\.component), samples: try plane.texture.rgba32FloatTexels()) }
        return TexelBand(uniform: found.measure.least, planes: held, endIndex: lines.count * width)
    }

    func linesAtOnce(reading lanes: [material_lane], writing bytes: Int) -> Int {
        let texel = 2 * lanes.count * MemoryLayout<Float>.stride + bytes
        let texels = min(1 << 20, PixelBudget.memory.bytes / (4 * max(1, texel)))
        return max(1, texels / (16 * domain.width)) * 16
    }
}
