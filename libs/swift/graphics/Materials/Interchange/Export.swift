internal import Concurrency
internal import Encoding
public import Foundation
internal import Imaging
internal import MaterialsLayout
internal import OrderedCollections
public import Rendering
internal import Synchronization
public import USDKit

// --- [TYPES] ---------------------------------------------------------------------------

public enum MaterialFormat: String, CaseIterable, Sendable {
    public enum Container: String, CaseIterable, Sendable {
        case glb
        case gltf
        case usdz
        case usda
        case usdc
        case mtlx
        case exr

        public init?(_ url: URL) { self.init(rawValue: url.pathExtension.lowercased()) }

        public var format: MaterialFormat {
            switch self {
            case .glb, .gltf: .gltf
            case .usdz, .usda, .usdc: .usd
            case .mtlx: .materialX
            case .exr: .properties
            }
        }
    }

    case gltf
    case usd = "preview_surface"
    case materialX = "open_pbr"
    case properties = "exr"

    public var containers: [Container] { Container.allCases.filter { container in container.format == self } }
    public var extensions: [String] { containers.map(\.rawValue) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialBake {

    // --- [INSPECTING]

    @concurrent public func outcomes(in delivery: MaterialDelivery) async throws(RenderingError) -> [MaterialDelivery.Outcome] {
        delivery.outcomes(for: try await turns.withLock { () async throws(RenderingError) in try await findings() })
    }

    @concurrent public func outcomes(in profile: TextureProfile) async throws(RenderingError) -> [MaterialDelivery.Outcome] {
        let place = "deliveries.textures"
        let delivery = try RenderingError.require(library.deliveries["textures"], or: .refused(.init(.missing, at: place, stating: "The listing states no \(place)")))
        return try await turns.withLock { () async throws(RenderingError) in
            let packing = try await packing(of: profile)
            let initial = packing.credits.map(\.lost)
            let lost = try await scan(
                packing.creditedRows, within: packing.found, scratch: packing.scratch, starting: { initial },
                { texels, _ in
                    var part = initial
                    packing.compare(texels.span, losing: &part)
                    return part
                },
                take: { lost, parts in
                    lost.indices.forEach { index in lost[index] = parts.reduce(lost[index]) { mask, part in mask | part[index] } }
                    return zip(packing.credits, lost).allSatisfy { credit, lost in !credit.isOpen || lost == credit.whole }
                })
            return packing.outcomes(in: delivery, losing: lost)
        }
    }

    func findings(reporting report: BakeProgress? = nil) async throws(RenderingError) -> MaterialFindings {
        switch assessed.withLock({ held in held?.found }) {
        case let found?: return found
        case nil:
            var initial = try MaterialFindings(try await measured(reporting: report?.part(0, of: 2)), over: domain, in: library, cost: cost)
            let verdicts = Dictionary(grouping: MaterialDelivery.Condition.allCases) { condition in condition.verdict(on: initial) }
            let open = verdicts[nil] ?? []
            initial.seen = Set(verdicts[true] ?? [])
            let rows = open.reduce(initial.isPartial ? material_property.coverage.rows : 0) { rows, condition in rows | condition.rows }
            let found = try await scan(
                rows, within: initial, reporting: report?.part(1, of: 2), starting: { initial },
                { texels, _ in
                    let seen = open.filter { condition in texels.contains { texel in texel.isCovered && condition.holds(texel) } }
                    return (isCut: texels.contains { texel in !texel.isCovered }, seen: seen)
                },
                take: { found, parts in
                    found.seen.formUnion(parts.lazy.flatMap(\.seen))
                    found.isCut = found.isCut || parts.contains(where: \.isCut)
                    return found.seen.isSuperset(of: open) && (found.isCut || !found.isPartial)
                })
            assessed.withLock { held in held = (found, nil) }
            return found
        }
    }

    private func packing(of profile: TextureProfile, reporting report: BakeProgress? = nil) async throws(RenderingError) -> TextureProfile.Packing {
        switch assessed.withLock({ held in held?.packing }) {
        case let packing? where packing.profile == profile: return packing
        default:
            try profile.requireWhole(in: library)
            let found = try await findings(reporting: report?.part(0, of: 2))
            let endless = profile.sources.filter(found.isEndless)
            let reads = endless.map { property in { @Sendable [library] (texel: material_texel) in library.values(property, of: texel) } }
            let bounds = try await bounds(of: reads, from: endless.rows, within: found, reporting: report?.part(1, of: 2)) { texel in texel }
            let packing = TextureProfile.Packing(profile, of: found, fitting: Dictionary(uniqueKeysWithValues: zip(endless, bounds)))
            assessed.withLock { held in held = (found, packing) }
            return packing
        }
    }

    // --- [WRITING]

    @concurrent public func write(
        to url: URL, on shape: MaterialShape? = .sheet(), packaging options: USDStage.ExportOptions? = nil, progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) -> [URL] {
        let ending = MaterialFormat.Container(url)
        try RenderingError.require(options == nil || ending == .usdz, .parameters)
        let container = try RenderingError.require(
            ending,
            or: .refused(
                .init(.unsupported, stating: "\(url.lastPathComponent) ends on \(url.pathExtension), and a material is written as \(MaterialFormat.Container.allCases.map(\.rawValue).formatted())")))
        return try await turns.reporting(progress) { report async throws(RenderingError) in
            let found = try await findings(reporting: report?.part(0, of: 2))
            let output = report?.part(1, of: 2)
            return switch container.format {
            case .gltf: try await writeGltf(to: url, on: shape, from: found, isPacked: container == .glb, reporting: output)
            case .usd: try await writeUsd(to: url, on: shape, from: found, packaging: container == .usdz ? options ?? [] : nil, reporting: output)
            case .materialX: try await writeMaterialX(to: url, from: found, reporting: output)
            case .properties: try await writeProperties(to: url, from: found, reporting: output)
            }
        }
    }

    @concurrent public func write(_ profile: TextureProfile, to folder: URL, named stem: String, progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) -> [URL] {
        try await turns.reporting(progress) { report async throws(RenderingError) in
            let packing = try await packing(of: profile, reporting: report?.part(0, of: 2))
            let pictures = try packing.pictures(named: stem, over: domain)
            return try await deliver(to: folder) { staging async throws(RenderingError) in
                try await write(pictures, to: staging, from: packing.rows, within: packing.found, reporting: report?.part(1, of: 2), scratch: packing.scratch, packing.project)
                return pictures.map { picture in picture.file.name }
            }
        }
    }

    func delivered(to url: URL, _ write: (URL) async throws(RenderingError) -> [String]) async throws(RenderingError) -> [URL] {
        let published = try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in try await write(staging) + [url.lastPathComponent] }
        return published.suffix(1) + published.dropLast()
    }

    private func writeProperties(to url: URL, from found: MaterialFindings, reporting report: BakeProgress?) async throws(RenderingError) -> [URL] {
        let varying = library.independent.filter { channel in found.varies(channel.property) }
        let channels = varying.isEmpty ? [library.properties[.base]].compactMap(\.self) : varying
        let layers = channels.map { channel in OpenEXR.Layer(channel.exchange, channels: Array((channel.isColor ? ["R", "G", "B", "A"] : ["X", "Y", "Z", "W"]).prefix(channel.lanes))) }
        let stored = Set(channels.flatMap(\.components))
        let limits = channels.lazy.map { channel in
            let ranges = channel.components.map(found.range)
            return (channel.exchange, [ranges.map(\.lowerBound.finiteValue), ranges.map(\.upperBound.finiteValue)])
        }
        let reached = found.isPartial ? [] : [("material:limits", try MaterialFindings.json(Dictionary(uniqueKeysWithValues: limits)))]
        let stated =
            try [("colorInteropID", "data"), ("material:properties", MaterialFindings.json(library.channels.values.elements))] + reached
            + found.fields(over: domain) { component in !stored.contains(component) }
        let file = OpenEXR(width: domain.width, height: domain.height, layers: layers, attributes: OrderedDictionary(uniqueKeysWithValues: stated))
        let values = channels.count * MemoryLayout<SIMD4<Float>>.stride
        let samples = stored.count * MemoryLayout<UInt32>.stride
        let plan = try TexelBand(self, reading: channels.map(\.property).rows, within: found, writing: values, scratch: 4 * samples, block: file.compression == .block ? 16 : 1)
        try await PixelBudget.memory.holding(plan.bytes) { () async throws(RenderingError) in
            var band = plan
            try await file.write(to: url, linesAtOnce: plan.linesAtOnce) { lines async throws(RenderingError) in
                try await band.load(lines, from: self)
                let output = try await channels.concurrentMap { [band] channel throws(RenderingError) in try band.values(of: channel, lines: lines.count) }
                report?(Double(lines.upperBound) / Double(domain.height))
                return output
            }
        }
        return [url]
    }
}

extension MaterialFindings {
    static func json(_ value: some Encodable) throws(RenderingError) -> String {
        try RenderingError.bridging(as: RenderingError.unwritten) { String(decoding: try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encode(value), as: UTF8.self) }
    }

    func statement(for format: MaterialFormat, over domain: MaterialProgram.Domain, besides others: Set<material_property> = []) throws(RenderingError) -> [String: String] {
        let lost = library.deliveries[format.rawValue]?.outcomes(for: self).filter { outcome in outcome.rule.fidelity == .dropped }.map(\.property) ?? []
        let dropped = others.union(lost)
        let omitted = Set(library.stored.filter { channel in dropped.contains(channel.property) }.flatMap(\.components))
        return try Dictionary(uniqueKeysWithValues: fields(over: domain, where: omitted.contains))
    }

    func fields(over domain: MaterialProgram.Domain, white: Float? = nil, where isStated: (Int) -> Bool) throws(RenderingError) -> [(String, String)] {
        let rows = library.independent.map { channel in (name: channel.exchange, lanes: channel.components.map { component in isStated(component) ? constant(at: component)?.finiteValue : nil }) }
        let whole = rows.filter { row in !row.lanes.contains(nil) }.map { row in (row.name, row.lanes.compactMap(\.self)) }
        let parts = rows.filter { row in row.lanes.contains(nil) }.flatMap { row in row.lanes.enumerated().compactMap { lane, value in value.map { value in ("\(row.name).\(lane)", value) } } }
        let texel = domain.placement.texel
        let fields: [(String, String?)] = [
            ("material:texel", try Self.json(Dictionary(whole) { first, _ in first })), ("material:components", parts.isEmpty ? nil : try Self.json(Dictionary(parts) { first, _ in first })),
            ("material:texel-meters", texel > 0 ? "\(Double(texel))" : nil), ("material:uaddressmode", domain.across.names.address), ("material:vaddressmode", domain.down.names.address),
            ("material:texcoord", domain.positions == nil ? nil : ""), ("material:emission_luminance", white.map { value in "\(value.finiteValue)" })
        ]
        return fields.compactMap { name, text in text.map { text in (name, text) } }
    }
}

extension Float { var finiteValue: Self { isFinite ? self : isNaN ? 0 : (sign == .minus ? -.greatestFiniteMagnitude : .greatestFiniteMagnitude) } }

extension URL { var stem: String { deletingPathExtension().lastPathComponent } }
