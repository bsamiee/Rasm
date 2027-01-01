internal import Encoding
public import Files
public import Foundation
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

public struct Archive: Sendable {
    public enum MeasurementError: LocalizedError {
        case missing(String)
        case unavailable
        case limit
        case unordered
        case interrupted(Experiment.Stage)
        case unmatched(String)

        public var errorDescription: String? {
            switch self {
            case .missing(let name): "No measurement for \(name)."
            case .unavailable: "The selected device or route is unavailable."
            case .interrupted(let stage): "The \(stage.rawValue) stream was interrupted during capture."
            case .unordered: "Report times must be in chronological order."
            case .limit: "Allow \(Experiment.budget.formatted()) for the measurement and \((Experiment.limit - Experiment.budget).formatted()) for cleanup."
            case .unmatched(let name): "No unique match for \(name)."
            }
        }
    }

    public let socket: URL
    let directory: URL
    private var index: JSONFile<[UUID]> { JSONFile(directory.appending(component: "runs.json")) }

    public init(state: URL) {
        socket = state.appending(component: "lab.sock")
        directory = state.appending(path: "Measurements", directoryHint: .isDirectory)
    }

    public func runs() throws(FileError) -> [UUID] { try index.read() ?? [] }

    private func url(_ run: UUID) -> URL { directory.appending(component: run.uuidString).appendingPathExtension("lzfse") }

    @concurrent public func record(_ capture: Capture) async throws(any Error) {
        try Task.checkCancellation()
        try directory.createDirectory()
        let path = url(capture.id)
        let ids = try runs()
        let data = try (JSONEncoder().encode(capture) as NSData).compressed(using: .lzfse)
        try Task.checkCancellation()
        try path.writeAtomically(data as Data, replacing: false)
        do throws(FileError) { try index.write(ids + [capture.id]) } catch let writeError {
            do throws(FileError) {
                let indexed = try runs().contains(capture.id)
                try (indexed ? nil : path)?.remove()
            } catch { throw writeError.adding([error]) }
            throw writeError
        }
        try update(capture)
    }

    @concurrent public func load(_ stream: Experiment.Stream) async throws(any Error) -> (events: [(time: Duration, scroll: WheelEvent.Quartz)], source: String) {
        try Task.checkCancellation()
        switch stream {
        case .capture(let id, let stage, let device):
            let capture = try read(id)
            try MeasurementError.require(capture.interruptions[stage] == nil, .interrupted(stage))
            let events = capture.outputs.lazy.filter { $0.stage == stage && (device == nil || $0.device == device) }
            return (events.compactMap { event in event.scroll.map { (event.time, $0) } }, "\(id.uuidString)\tstage: \(stage.rawValue)\tdevice: \(device?.uuidString ?? "all")")
        case .recording(let events, let name): return (events.map { (.nanoseconds($0.timestamp), $0) }, name)
        }
    }

    public func read(_ run: UUID) throws(any Error) -> Capture {
        try Task.checkCancellation()
        let data = try MeasurementError.require(url(run).contents(), or: .missing(run.uuidString))
        let capture = try JSONDecoder().decode(Capture.self, from: (data as NSData).decompressed(using: .lzfse) as Data)
        try MeasurementError.require(capture.id == run, .unmatched(run.uuidString))
        return capture
    }
}
