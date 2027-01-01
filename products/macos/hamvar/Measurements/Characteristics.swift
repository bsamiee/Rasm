internal import Desktop
internal import Encoding
internal import Files
public import Foundation
internal import Host
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

public struct RouteReading: Codable, Sendable {
    private enum Path: String, Codable, Sendable {
        case service = "service-client"
        case registry = "service-registry"
    }

    public let key: String
    private let path: Path
    private let attempt: String
    private let accepted: Bool
    private let effect: String
    private let source: UUID
    private let mark: Record.Mark
    public let restored: Bool
    public let failure: String?

    public init(field: PointerFilter.Update.Field, rollback: PointerFilter.Update.Field?, source: UUID) {
        (key, path) =
            switch field.address {
            case .service(let name): (name, .service)
            case .registry(let name): (name, .registry)
            }
        let after = rollback?.observed ?? .unavailable(nil)
        attempt = String(describing: field.attempt)
        accepted = field.attempt.isAccepted && field.failure == nil
        restored =
            switch field.original {
            case .unavailable, .malformed: false
            case .value, .absent: rollback?.failure == nil && after == field.original
            }
        self.source = source
        mark = .measured
        let submitted = field.encoded.map { String(describing: $0) } ?? "none"
        effect = "original: \(field.original)\trequested: \(submitted)\tobserved: \(field.observed)\tfinal: \(after)"
        let issues = [field.failure, rollback?.failure].compactMap { $0?.localizedDescription }
        failure = issues.isEmpty ? nil : issues.joined(separator: ", ")
    }

    public var summary: String {
        let identity = "key: \(key)\tpath: \(path.rawValue)\tattempt: \(attempt)\taccepted: \(accepted)\trestored: \(restored)"
        return "\(identity)\t\(effect)\tsource: \(source.uuidString)" + (failure.map { "\tfailure: \($0)" } ?? "")
    }
}

private struct Record: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case model, unit, host, display, person }

    enum Mark: String, Codable, Sendable { case measured, inferred, sourced }

    struct Fact: Codable, Sendable {
        let value: Double
        let unit: String
        let mark: Mark
        let source: UUID
        let read: String
    }

    struct Relation: Codable, Sendable {
        let id: String
        let reads: [String]
        let mark: Mark
        let source: UUID
        var verified = "none"
    }

    struct Distribution: Codable, Sendable {
        let unit: String
        let samples: Int
        let quantiles: [String: Double]
        let bins: [[Double]]
        let mark: Mark
        let source: UUID

        init(_ rates: [Double], unit: String, countSpeed: Double, source: UUID) throws(PointerError) {
            let distribution = SpeedDistribution(rates)
            samples = rates.count
            quantiles = Dictionary(uniqueKeysWithValues: [10, 50, 90, 99].compactMap { rank in distribution.quantile(Double(rank) / 100).map { ("p\(rank)", $0) } })
            bins = try distribution.bins(countSpeed: countSpeed).map { [$0.speeds.lowerBound, $0.speeds.upperBound, Double($0.count)] }
            (self.unit, self.source, mark) = (unit, source, .measured)
        }
    }

    let record: Kind
    let id: String
    var name: String?
    var of: String?
    var facts: [String: Fact] = [:]
    var routes: [RouteReading] = []
    var relations: [Relation] = []
    var distributions: [String: Distribution] = [:]

    var lines: [String] {
        let values = facts.sorted(using: KeyPathComparator(\.key, comparator: String.StandardComparator.lexical)).map { key, fact in
            "fact: \(key)\tvalue: \(fact.value)\tunit: \(fact.unit)\tmark: \(fact.mark.rawValue)\tsource: \(fact.source.uuidString)\tread: \(fact.read)"
        }
        let samples = distributions.sorted(using: KeyPathComparator(\.key, comparator: String.StandardComparator.lexical)).map { key, row in
            let quantiles = row.quantiles.sorted(using: KeyPathComparator(\.key, comparator: String.StandardComparator.lexical)).map { rank, value in "\(rank): \(value)" }.joined(separator: "\t")
            return "distribution: \(key)\tsamples: \(row.samples)\tunit: \(row.unit)\t\(quantiles)\tsource: \(row.source.uuidString)"
        }
        let models = relations.map { "relation: \($0.id)\treads: \($0.reads.joined(separator: ", "))\tmark: \($0.mark.rawValue)\tverified: \($0.verified)\tsource: \($0.source.uuidString)" }
        let labels = ["record: \(record.rawValue)", "id: \(id)", name.map { "name: \($0)" }, of.map { "of: \($0)" }]
        return [labels.compactMap(\.self).joined(separator: "\t")] + values + routes.map(\.summary) + samples + models
    }

    mutating func measure(_ key: String, _ value: Double?, unit: String, read: String, source: UUID, mark: Mark = .measured) {
        facts[key] = value.map { Fact(value: $0, unit: unit, mark: mark, source: source, read: read) } ?? facts[key]
    }
}

// --- [STORAGE] -------------------------------------------------------------------------

extension Archive {
    public static var host: String { "macos-\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)" }

    private func file(_ name: String) -> JSONFile<Record> { JSONFile(directory.appending(component: "Characteristics").appending(component: name).appendingPathExtension("json")) }

    public func history(for key: String) throws(any Error) -> [String] { try file(key).read()?.lines ?? [] }

    public func record(named name: String) throws(any Error) -> [String] { try MeasurementError.require(file(name).read(), or: .missing(name)).lines }

    public func record(_ routes: [RouteReading], for device: UUID) throws(any Error) {
        let file = file(device.uuidString)
        try file.url.deletingLastPathComponent().createDirectory()
        var record = try file.read() ?? Record(record: .unit, id: device.uuidString)
        record.routes += routes
        try file.write(record)
    }

    func update(_ capture: Capture) throws(any Error) {
        let streams = capture.streams
        let source = capture.id
        let info = ProcessInfo.processInfo
        let host = file(Self.host)
        try host.url.deletingLastPathComponent().createDirectory()
        var system = Record(record: .host, id: Self.host, name: try "\(info.operatingSystemProductVersion) (\(info.operatingSystemBuild))")
        system.measure("pointsPerLine", capture.devices.first?.pointsPerLine, unit: "pt/line", read: "CGEventSource.pixelsPerLine", source: source)
        try host.write(system)
        try capture.displays.forEach { display in
            let model = display.model.map { Instrument.model(vendor: $0.vendor, product: $0.product) }
            var row = Record(record: .display, id: display.uuid.uuidString, of: model)
            row.measure("width", display.reportedSizeMillimeters?.width, unit: "mm", read: "Display.reportedSizeMillimeters", source: source)
            row.measure("height", display.reportedSizeMillimeters?.height, unit: "mm", read: "Display.reportedSizeMillimeters", source: source)
            row.measure("scale", display.scale, unit: "px/pt", read: "Display.scale", source: source)
            row.measure("density", display.pointsPerMillimeter, unit: "pt/mm", read: "Display.pointsPerMillimeter", source: source, mark: .inferred)
            try file(row.id).write(row)
        }
        let person = file("owner")
        var owner = try person.read() ?? Record(record: .person, id: "owner")
        try capture.devices.forEach { device in
            try Task.checkCancellation()
            let reports = streams[device.id, default: []]
            let activity = try device.activity(reports)
            let key = device.id.uuidString
            let unitFile = file(key)
            var unit = try unitFile.read() ?? Record(record: .unit, id: key)
            (unit.name, unit.of) = (device.name, device.model ?? unit.of)
            unit.measure("fineStepsPerNotch", device.fineStepsPerNotch, unit: "steps/notch", read: "Wheel subdivision", source: source)
            unit.measure("resolution", device.sensor?.dpi, unit: "dpi", read: "Sensor resolution", source: source)
            let inferred = device.sensor?.reportRate == nil
            unit.measure(
                "reportRate", activity.sensor?.reportRate, unit: "Hz", read: inferred ? "Median report interval" : "Sensor report rate", source: source, mark: inferred ? .inferred : .measured)
            unit.relations = device.relations(source: source)
            try unitFile.write(unit)
            try device.model.map { model in
                let modelFile = file(model)
                var record = try modelFile.read() ?? Record(record: .model, id: model, name: device.name)
                record.measure("defaultResolution", device.defaultDPI.map(Double.init), unit: "dpi", read: "Sensor default", source: source)
                try modelFile.write(record)
            }
            let series = [("scrolling", activity.scrolling), ("pan", activity.pan)]
            try series.forEach { name, rates in
                try rates.min().map { step in owner.distributions[key + "." + name] = try Record.Distribution(rates, unit: "steps/s", countSpeed: step, source: source) }
            }
            switch activity.sensor {
            case let sensor? where !activity.tracking.isEmpty:
                owner.distributions[key + ".tracking"] = try Record.Distribution(activity.tracking, unit: "cm/s", countSpeed: sensor.countSpeed, source: source)
            default: break
            }
        }
        try person.write(owner)
    }
}

extension Instrument {
    fileprivate func relations(source: UUID) -> [Record.Relation] {
        func model(_ curve: AccelerationCurve) -> String {
            switch curve.source {
            case .table: "table"
            case .parametric(let parameters): parameters[.parabolic] == 0 && parameters[.cubic] == 0 && parameters[.quartic] == 0 ? "linear" : "parametric"
            }
        }
        let hand = sensor.map { _ in Record.Relation(id: "pointer.handSpeed", reads: ["unit.resolution", "run.inputs.time", "run.inputs.counts"], mark: .sourced, source: source) }
        let motion = tracking.map { Record.Relation(id: "pointer.macos." + model($0.curve), reads: ["run.tracking", "run.inputs.counts"], mark: .sourced, source: source) }
        let wheel = (scrolling ?? horizontal).map { Record.Relation(id: "scroll.macos." + model($0.curve), reads: ["run.scrolling", "host.pointsPerLine"], mark: .sourced, source: source) }
        return [hand, motion, wheel].compactMap(\.self)
    }
}
