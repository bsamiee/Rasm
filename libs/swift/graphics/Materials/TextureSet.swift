internal import CoreGraphics
internal import Foundation
internal import ImageIO
internal import Imaging
internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

struct TextureSet {
    private struct Match {
        let name: String
        var kind: TextureNames.Kind
        let material: String
        let resolution: Int
        let text: [String: String]

        var isStated: Bool { text["material:texture"] != nil }
        var pointsDown: Bool { kind.file.lanes.contains { lane in lane.property == .geometry_normal && lane.isInverted } }
        var order: (Int, Int, Int, Int) { (isStated ? 0 : 1, kind.file.lanes.contains(where: \.isInverted) ? 1 : 0, -resolution, name.lowercased().hasSuffix("jpg") ? 1 : 0) }
    }

    private static let ports: [material_property: String] = [
        .base_metalness: "metalness", .joined_roughness: "roughness", .specular_roughness: "roughness", .geometry_opacity: "opacity", .visibility: "occlusion", .height: "height", .coat_height: "height",
        .coat_resolved_roughness: "coat_roughness", .coat_roughness: "coat_roughness"
    ]
    private static let colors: [material_property: (color: String, weight: String)] = [
        .color: ("color", "opacity"), .base: ("color", "opacity"), .emission: ("emission", "luminance"), .fuzz: ("fuzz", ""), .specular: ("specular", ""), .transmission: ("", "transmission"), .coat: ("", "coat"),
        .conductor: ("", "metalness")
    ]

    let library: MaterialLibrary
    let pictures: PictureFolder
    let width: Float
    let relief: Float?

    // --- [MATCHING]

    func surfaces(of names: [String]) throws(RenderingError) -> [PictureSurface] {
        let found = library.textureNames.found(names.map { name in URL(filePath: name).deletingPathExtension().lastPathComponent })
        let read = try zip(names, found).map { name, found throws(RenderingError) -> (name: String, match: Match?) in
            let text = name.lowercased().hasSuffix("png") ? pictures.data(name).map(PNG.text) ?? [:] : [:]
            let stated = try text["material:texture"].map { layout throws(RenderingError) in TextureNames.Kind(file: try TextureProfile.stated(layout, naming: library.channels)) }
            return (name, (stated ?? found.kind).map { kind in Match(name: name, kind: kind, material: found.material, resolution: found.resolution, text: text) })
        }
        let matches = read.compactMap(\.match)
        let down = matches.contains(where: \.pointsDown)
        let faced = matches.map { match in
            let points = match.kind.isFacingAssumed ? CoarsePicture(match.name, in: pictures)?.pointsDown ?? down : false
            var turned = match
            turned.kind.file.lanes = match.kind.file.lanes.map { lane in points && lane.index == 1 ? TextureProfile.Lane(lane.property, index: 1, isInverted: true) : lane }
            return turned
        }
        let groups = OrderedDictionary(grouping: faced) { match in match.material.lowercased() }
        let folder = pictures.folder.lastPathComponent
        let strange = read.filter { row in row.match == nil }.map(\.name)
        return groups.values.map { group in surface(group, named: group[0].material.isEmpty ? folder : group[0].material, leaving: groups.count == 1 ? strange : []) }
    }

    private func surface(_ group: [Match], named name: String, leaving strange: [String]) -> PictureSurface {
        let kept = group.sorted { one, other in one.order < other.order }.reduce(into: [Match]()) { held, match in
            let known = held.reduce(into: Set<[Int]>()) { lanes, other in lanes.formUnion(other.kind.lanes) }
            held += match.kind.lanes.isSubset(of: known) ? [] : [match]
        }
        let height = kept.first { match in match.kind.file.lanes.contains { lane in lane.property == .height } }
        let normal = kept.first { match in match.kind.file.lanes.contains { lane in lane.property == .geometry_normal } }
        let measured = height.flatMap { height in
            normal.flatMap { normal in
                CoarsePicture(normal.name, in: pictures).flatMap { facing in
                    CoarsePicture(height.name, in: pictures).flatMap { raised in facing.relief(of: raised, lane: height.kind.file.lanes.firstIndex { lane in lane.property == .height } ?? 0, pointsDown: normal.pointsDown) }
                }
            }
        }
        let text = kept.reduce(into: [String: String]()) { held, match in held.merge(match.text) { known, _ in known } }
        let raised = relief ?? measured.map { share in share * (text["material:texel-meters"].flatMap { texel in Float(texel) }.map { texel in texel * Float(height.flatMap { match in pictures.size(match.name)?.x } ?? 0) } ?? width) }
        let inputs = kept.flatMap { match in inputs(match, raisedBy: raised) }
        let named = inputs.filter { port, _ in !port.isEmpty }
        let left = group.filter { match in !kept.contains { other in other.name == match.name } }.map(\.name) + (height != nil && !named.contains { port, _ in port == "height" } ? [height?.name ?? ""] : [])
        let lost = kept.flatMap { match in match.kind.file.lanes.filter { lane in Self.ports[lane.property] == nil && Self.colors[lane.property] == nil && lane.property != .geometry_normal }.map { lane in "\(match.name): \(exchange(lane.property))" } }
        return PictureSurface(
            name: name, shader: MaterialXNode(name, "material_texture", "surfaceshader", OrderedDictionary(named) { first, _ in first }), statement: text, unread: strange + left + lost)
    }

    // --- [INPUTS]

    private func exchange(_ property: material_property) -> String { library.channels.values.first { channel in channel.property == property }?.exchange ?? "" }

    private func inputs(_ match: Match, raisedBy relief: Float?) -> [(String, MaterialXNode.Value)] {
        let (file, stem) = (match.kind.file, "\(match.material)_\(match.name)")
        let image = MaterialXNode(
            stem, "image", "vector4",
            [
                "file": .file(match.name, colorSpace: file.isColor ? "srgb_texture" : nil), "uaddressmode": .text(match.text["material:uaddressmode"] ?? "periodic"),
                "vaddressmode": .text(match.text["material:vaddressmode"] ?? "periodic")
            ])
        func range(_ lane: TextureProfile.Lane) -> (low: Float, high: Float)? {
            match.text["material:\(exchange(lane.property)).\(lane.index)"].map { text in text.split { letter in "[], ".contains(letter) }.compactMap { part in Float(part) } }.flatMap { ends in
                ends.count == 2 ? (ends[0], ends[1]) : nil
            }
        }
        func single(_ place: Int) -> MaterialXNode.Value {
            let (lane, own) = (file.lanes[place], image.value(["r", "g", "b", "a"][place]))
            let upright: MaterialXNode.Value = lane.isInverted ? .node(MaterialXNode("\(stem)_\(place)_flip", "invert", "float", ["in": own])) : own
            return range(lane).map { ends in .node(MaterialXNode("\(stem)_\(place)_range", "remap", "float", ["in": upright, "outlow": .number(ends.low), "outhigh": .number(ends.high)])) } ?? upright
        }
        return file.lanes.enumerated().compactMap { place, lane -> (String, MaterialXNode.Value)? in
            switch (lane.property, lane.index) {
            case (.geometry_normal, 0):
                let isDown = file.lanes.contains { lane in lane.property == .geometry_normal && lane.index == 1 && lane.isInverted }
                return ("normal", .node(MaterialXNode("\(stem)_frame", "normalmap", "vector3", ["in": .node(image), "scale": .pair(SIMD2(1, isDown ? -1 : 1))])))
            case (.geometry_normal, _): return nil
            case (.height, _), (.coat_height, _):
                let isStated = range(lane) != nil
                return isStated ? ("height", single(place)) : relief.map { relief in ("height", .node(MaterialXNode("\(stem)_relief", "multiply", "float", ["in1": single(place), "in2": .number(relief)]))) }
            case (let property, 0) where Self.colors[property] != nil && file.lanes.count > 2:
                let most = range(lane)?.high ?? 1
                return (Self.colors[property]?.color ?? "", most == 1 ? .node(image) : .node(MaterialXNode("\(stem)_scaled", "multiply", "color3", ["in1": .node(image), "in2": .number(most)])))
            case (let property, 3) where Self.colors[property] != nil: return (Self.colors[property]?.weight ?? "", single(place))
            case (let property, _): return Self.ports[property].map { port in (port, single(place)) }
            }
        }
    }
}

// --- [MEASURING] -----------------------------------------------------------------------

private struct CoarsePicture {
    private static let cells = 512

    let width: Int
    let height: Int
    private let values: [SIMD4<Float>]

    init?(_ name: String, in pictures: PictureFolder) {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: Self.cells] as CFDictionary
        switch pictures.image(name).flatMap({ source in CGImageSourceCreateThumbnailAtIndex(source, 0, options) }) {
        case nil: return nil
        case let image?:
            let space = image.colorSpace.flatMap { space in space.model == .rgb ? space : nil } ?? CGColorSpaceCreateDeviceRGB()
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            bytes.withUnsafeMutableBytes { bytes in
                let context = unsafe CGContext(
                    data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            (width, height) = (image.width, image.height)
            values = (0..<image.width * image.height).map { texel in SIMD4<Float>(SIMD4(bytes[4 * texel], bytes[4 * texel + 1], bytes[4 * texel + 2], 255)) / 255 }
        }
    }

    var pointsDown: Bool? {
        let whole = compared { x, y in
            (SIMD2(slope(x, y + 1).x - slope(x, y - 1).x, 0), SIMD2(slope(x + 1, y).y - slope(x - 1, y).y, 0))
        }
        let share = whole.x / max((whole.y * whole.z).squareRoot(), .leastNormalMagnitude)
        return abs(share) > 0.02 ? share < 0 : nil
    }

    func relief(of raised: Self, lane: Int, pointsDown: Bool) -> Float? {
        func level(_ x: Int, _ y: Int) -> Float { raised.values[min(y * raised.height / height, raised.height - 1) * raised.width + min(x * raised.width / width, raised.width - 1)][lane] }
        let whole = compared { x, y in
            (slope(x, y) * SIMD2(1, pointsDown ? -1 : 1), SIMD2(level(x + 1, y) - level(x - 1, y), level(x, y + 1) - level(x, y - 1)) * Float(width) / 2)
        }
        let alike = whole.x / max((whole.y * whole.z).squareRoot(), .leastNormalMagnitude)
        return abs(alike) > 0.2 ? whole.x / max(whole.z, .leastNormalMagnitude) : nil
    }

    private func slope(_ x: Int, _ y: Int) -> SIMD2<Float> {
        let normal = values[y * width + x] * 2 - 1
        return SIMD2(-normal.x, normal.y) / max(normal.z, 0.05)
    }

    private func compared(_ pair: (Int, Int) -> (SIMD2<Float>, SIMD2<Float>)) -> SIMD3<Float> {
        (1..<max(1, height - 1)).reduce(.zero) { whole, y in
            (1..<max(1, width - 1)).reduce(whole) { held, x in
                let (one, other) = pair(x, y)
                return held + SIMD3((one * other).sum(), (one * one).sum(), (other * other).sum())
            }
        }
    }
}
