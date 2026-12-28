internal import Concurrency
internal import CoreGraphics
internal import Foundation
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

    private static let previewed = [
        "base_color": "diffuseColor", "specular_color": "specularColor", "specular_roughness": "roughness", "geometry_opacity": "opacity", "emission_color": "emissiveColor", "coat_weight": "clearcoat",
        "coat_roughness": "clearcoatRoughness", "geometry_normal": "normal"
    ]

    let library: MaterialLibrary
    let pictures: PictureFolder
    let width: Float
    let relief: Float?

    // --- [MATCHING]

    func surfaces(of names: [String]) async -> [SurfaceGraph] {
        let texts = names.map { name in (try? name.fileType == "png" ? pictures.data(name) : nil).map { data in PNG.text(in: data) } ?? [:] }
        let stated = texts.map { text in text["material:texture"].flatMap { layout in try? TextureProfile.stated(layout, naming: library.channels) }.map { file in TextureNames.Kind(file: file) } }
        let found = library.textureNames.found(names.map { name in URL(filePath: name).deletingPathExtension().lastPathComponent }, stated: stated)
        let read = names.indices.map { index -> (name: String, match: Match?) in
            let (name, known) = (names[index], found[index])
            return (name, (stated[index] ?? known.kind).map { kind in Match(name: name, kind: kind, material: known.material, resolution: known.resolution, text: texts[index]) })
        }
        let matches = read.compactMap { row in row.match }
        let down = matches.contains(where: \.pointsDown)
        let faced = await matches.concurrentMap { match in
            let seen = await coarse(match.kind.isFacingAssumed ? match : nil)
            let points = match.kind.isFacingAssumed && seen?.pointsDown ?? down
            var turned = match
            turned.kind.file.lanes = match.kind.file.lanes.map { lane in points && lane.index == 1 ? TextureProfile.Lane(lane.property, index: 1, isInverted: true) : lane }
            return turned
        }
        let groups = OrderedDictionary(grouping: faced) { match in match.material.lowercased() }
        let strange = read.filter { row in row.match == nil }.map { row in row.name }
        return await groups.values.elements.concurrentMap { group in
            await surface(group, named: group[0].material.isEmpty ? pictures.title : group[0].material, leaving: groups.count == 1 ? strange : [])
        }
    }

    private func surface(_ group: [Match], named name: String, leaving strange: [String]) async -> SurfaceGraph {
        let kept = group.sorted { one, other in one.order < other.order }.reduce(into: [Match]()) { held, match in
            let known = held.reduce(into: Set<[Int]>()) { lanes, other in lanes.formUnion(other.kind.lanes) }
            held += match.kind.lanes.isSubset(of: known) ? [] : [match]
        }
        func holding(_ property: material_property) -> (match: Match, lane: Int)? {
            kept.lazy.compactMap { match in match.kind.file.lanes.firstIndex { lane in lane.property == property }.map { lane in (match: match, lane: lane) } }.first
        }
        let (height, normal) = (holding(.height) ?? holding(.coat_height), holding(.geometry_normal))
        let (raised, facing) = await (coarse(height?.match), coarse(normal?.match))
        let measured = raised.flatMap { raised in facing?.relief(of: raised, lane: height?.lane ?? 0, pointsDown: normal?.match.pointsDown ?? false) }
        let text = kept.reduce(into: [String: String]()) { held, match in held.merge(match.text) { known, _ in known } }
        let span = text["material:texel-meters"].flatMap { texel in Float(texel) }.map { texel in texel * Float(height.flatMap { height in try? pictures.picture(height.match.name).get().size.x } ?? 0) } ?? width
        let lift = relief ?? measured.map { share in share * span }
        var graph = SurfaceGraph(name, stating: OrderedDictionary(uniqueKeysWithValues: text.sorted { one, other in one.key < other.key }))
        let inputs = kept.flatMap { match in ports(of: match, raisedBy: lift, into: &graph) }
        let named = OrderedDictionary(inputs.compactMap { port, value, _ in port.map { port in (port, value) } }) { first, _ in first }
        let isDivided = named["base_color"] != nil && named["specular_color"] != nil && named["base_metalness"] == nil
        let usual: OrderedDictionary<String, SurfaceGraph.Value> = isDivided
            ? ["useSpecularWorkflow": .integer(1), "opacityMode": .text("presence")]
            : [
                "specular_roughness": .number(0.5), "emission_luminance": .number(1), "fuzz_weight": .number(named["fuzz_color"] == nil ? 0 : 1),
                "transmission_color": named["base_color"] ?? .color(.one)
            ]
        let known = isDivided ? [:] : constants(in: text)
        let told = isDivided ? OrderedDictionary(uniqueKeysWithValues: named.map { port, value in (Self.previewed[port] ?? port, value) }) : named
        graph.surface = graph.add("surface", (isDivided ? SurfaceModel.preview : .openPbr).rawValue, "surfaceshader", usual.merging(known) { _, own in own }.merging(told) { _, own in own })
        graph.unread = strange + group.filter { match in !kept.contains { other in other.name == match.name } }.map(\.name) + inputs.filter { row in row.port == nil }.map { row in row.source }
        return graph
    }

    private func coarse(_ match: Match?) async -> CoarsePicture? {
        switch match {
        case let match?: await CoarsePicture(match.name, in: pictures)
        case nil: nil
        }
    }

    // --- [INPUTS]

    private func constants(in text: [String: String]) -> OrderedDictionary<String, SurfaceGraph.Value> {
        let stated = text["material:texel"].flatMap { text in try? JSONDecoder().decode([String: [Float]].self, from: Data(text.utf8)) } ?? [:]
        let ports = library.channels.values.flatMap { channel -> [(String?, SurfaceGraph.Value)] in
            let lanes = stated[channel.exchange] ?? []
            let color: [(String?, SurfaceGraph.Value)] = lanes.count < 3 ? [] : [(port(of: TextureProfile.Lane(channel.property)), .color(SIMD3(lanes[0], lanes[1], lanes[2])))]
            let single: [(String?, SurfaceGraph.Value)] = lanes.count == 1 ? [(channel.exchange, .number(lanes[0]))] : lanes.count == 4 ? [(port(of: TextureProfile.Lane(channel.property, index: 3)), .number(lanes[3]))] : []
            return color + single
        }
        return OrderedDictionary(ports.compactMap { port, value in port.flatMap { port in SurfaceInput(rawValue: port).map { _ in (port, value) } } }) { first, _ in first }
    }

    private func port(of lane: TextureProfile.Lane) -> String? {
        let channel = library.channels.values.first { channel in channel.property == lane.stored }
        return switch (lane.stored, lane.index) {
        case (.color, 0...2), (.base, 0...2): "base_color"
        case (.color, _): "geometry_opacity"
        case (.conductor, 3): "base_metalness"
        case (.visibility, _): "occlusion"
        case (.height, _), (.coat_height, _): "displacement"
        case (.emission, 3): "emission_luminance"
        case (_, 3): channel.map { channel in "\(channel.exchange.replacing("_color", with: ""))_weight" }
        case (_, _): channel?.exchange
        }
    }

    private func ports(of match: Match, raisedBy relief: Float?, into graph: inout SurfaceGraph) -> [(port: String?, value: SurfaceGraph.Value, source: String)] {
        let file = match.kind.file
        let image = graph.add(
            match.name, "image", "vector4",
            [
                "file": .file(match.name, colorSpace: file.isColor ? "srgb_texture" : nil), "uaddressmode": .text(match.text["material:uaddressmode"] ?? "periodic"),
                "vaddressmode": .text(match.text["material:vaddressmode"] ?? "periodic")
            ])
        func range(_ lane: TextureProfile.Lane) -> (low: Float, high: Float)? {
            let exchange = library.channels.values.first { channel in channel.property == lane.property }?.exchange ?? ""
            let ends = match.text["material:\(exchange).\(lane.index)"]?.split { letter in "[], ".contains(letter) }.compactMap { part in Float(part) } ?? []
            return ends.count == 2 ? (ends[0], ends[1]) : nil
        }
        return file.lanes.enumerated().compactMap { place, lane -> (port: String?, value: SurfaceGraph.Value, source: String)? in
            let (port, ends) = (self.port(of: lane), range(lane))
            let own = image.outlet(["r", "g", "b", "a"][place])
            let upright = lane.isInverted ? graph.add("\(match.name) \(place) flip", "invert", "float", ["in": own]) : own
            let single = ends.map { ends in graph.add("\(match.name) \(place) range", "remap", "float", ["in": upright, "outlow": .number(ends.low), "outhigh": .number(ends.high)]) } ?? upright
            let isKnown = port.map { port in SurfaceInput(rawValue: port) != nil } ?? false
            let isColor = file.lanes.count > 2 && file.lanes.filter { other in other.property == lane.property }.count > 2
            return switch (lane.property, lane.index) {
            case (.geometry_normal, 0):
                (port, graph.add("\(match.name) frame", "normalmap", "vector3", ["in": image, "scale": .pair(SIMD2(1, match.pointsDown ? -1 : 1))]), match.name)
            case (.geometry_normal, _), (_, 1...2) where isColor: nil
            case (.height, _) where ends == nil, (.coat_height, _) where ends == nil: (relief == nil ? nil : port, graph.scaled("\(match.name) relief", single, by: .number(relief ?? 0)), match.name)
            case (_, 0) where isColor: (isKnown ? port : nil, graph.scaled("\(match.name) \(place)", image, by: .number(ends?.high ?? 1)), match.name)
            case (_, _): (isKnown ? port : nil, single, "\(match.name): \(port ?? "")")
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

    init?(_ name: String, in pictures: PictureFolder) async {
        let decoded = await Result { () async throws(RenderingError) in try await pictures.image(name).decode(longestSide: Self.cells) }
        switch decoded {
        case .failure: return nil
        case .success(let image):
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
