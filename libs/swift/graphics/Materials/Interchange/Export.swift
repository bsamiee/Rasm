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

public enum MaterialFormat: CaseIterable, Sendable {
    case gltf
    case usd
    case materialX
    case properties

    public var extensions: [String] {
        switch self {
        case .gltf: ["glb", "gltf"]
        case .usd: ["usdz", "usda", "usdc"]
        case .materialX: ["mtlx"]
        case .properties: ["exr"]
        }
    }

    public var delivery: String {
        switch self {
        case .gltf: "gltf"
        case .usd: "preview_surface"
        case .materialX: "open_pbr"
        case .properties: "exr"
        }
    }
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
            var lost = initial
            try await scan(packing.creditedRows, within: packing.found) { texels in
                texels.reduce(into: initial) { lost, texel in packing.compare(texel, losing: &lost) }
            } take: { parts in
                parts.forEach { part in lost.indices.forEach { index in lost[index] |= part[index] } }
                return zip(packing.credits, lost).allSatisfy { credit, lost in !credit.isOpen || lost == credit.whole }
            }
            return packing.outcomes(in: delivery, losing: lost)
        }
    }

    func findings(reporting report: BakeProgress? = nil) async throws(RenderingError) -> MaterialFindings {
        switch assessed.withLock({ held in held?.found }) {
        case let found?: return found
        case nil:
            var found = try MaterialFindings(try await measured(reporting: report?.part(0, of: 2)), over: domain, in: library)
            let verdicts = MaterialDelivery.Condition.allCases.map { condition in (condition: condition, isMet: condition.verdict(on: found)) }
            let open = verdicts.filter { verdict in verdict.isMet == nil }.map(\.condition)
            found.seen = Set(verdicts.filter { verdict in verdict.isMet == true }.map(\.condition))
            let rows = open.flatMap(\.sources.reads).rows | (found.isPartial ? material_property.coverage.rows : 0)
            try await scan(rows, within: found, reporting: report?.part(1, of: 2)) { texels in
                let covered = texels.lazy.filter(\.isCovered)
                return (isCut: !texels.allSatisfy(\.isCovered), seen: open.filter { condition in covered.contains(where: condition.holds) })
            } take: { parts in
                found.seen.formUnion(parts.flatMap(\.seen))
                found.isCut = found.isCut || parts.contains(where: \.isCut)
                return found.seen.isSuperset(of: open) && (found.isCut || !found.isPartial)
            }
            assessed.withLock { [found] held in held = (found, nil) }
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
        let kind = url.pathExtension.lowercased()
        try RenderingError.require(options == nil || kind == "usdz", .parameters)
        let names = MaterialFormat.allCases.flatMap(\.extensions).formatted()
        let format = try RenderingError.require(
            MaterialFormat.allCases.first { format in format.extensions.contains(kind) },
            or: .refused(.init(.unsupported, stating: "\(url.lastPathComponent) ends on \(kind), and a material is written as \(names)")))
        return try await turns.reporting(progress) { report async throws(RenderingError) in
            let found = try await findings(reporting: report?.part(0, of: 2))
            let output = report?.part(1, of: 2)
            return switch format {
            case .gltf: try await writeGltf(to: url, on: shape, from: found, reporting: output)
            case .usd: try await writeUsd(to: url, on: shape, from: found, packaging: kind == "usdz" ? options ?? [] : nil, reporting: output)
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
                try await write(pictures, to: staging, from: packing.rows, within: packing.found, reporting: report?.part(1, of: 2), packing.projected)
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
        let limits = channels.map { channel in
            let ranges = channel.components.map(found.range)
            return (channel.exchange, [ranges.map(\.lowerBound.finiteValue), ranges.map(\.upperBound.finiteValue)])
        }
        let reached = found.isPartial ? [] : [("material:limits", try MaterialFindings.json(Dictionary(uniqueKeysWithValues: limits)))]
        let stated =
            try [("colorInteropID", "data"), ("material:properties", MaterialFindings.json(library.channels.values.elements))] + reached
            + found.fields(over: domain) { component in !channels.contains { channel in channel.components.contains(component) } }
        let lanes = found.lanes(in: channels.map(\.property).rows)
        let file = OpenEXR(width: domain.width, height: domain.height, layers: layers, attributes: OrderedDictionary(uniqueKeysWithValues: stated))
        try await file.write(to: url, linesAtOnce: linesAtOnce(reading: lanes, writing: 2 * channels.count * MemoryLayout<SIMD4<Float>>.stride)) { lines async throws(RenderingError) in
            let band = try await band(lines, of: lanes, across: domain.width, within: found)
            report?(Double(lines.upperBound) / Double(domain.height))
            return channels.map(band.values)
        }
        return [url]
    }
}

extension MaterialFindings {
    static func json(_ value: some Encodable) throws(RenderingError) -> String {
        try RenderingError.bridging(as: RenderingError.unwritten) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        }
    }

    func statement(for format: MaterialFormat, over domain: MaterialProgram.Domain, besides others: Set<material_property> = []) throws(RenderingError) -> [String: String] {
        let lost = library.deliveries[format.delivery]?.outcomes(for: self).filter { outcome in outcome.rule.fidelity == .dropped }.map(\.property) ?? []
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
