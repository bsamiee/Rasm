internal import CryptoKit
internal import Darwin
internal import Foundation
internal import System

// --- [MODELS] --------------------------------------------------------------------------

private struct Status: Decodable {
    // --- [BUCKETS]

    struct Bucket: Codable, Equatable {
        enum CodingKeys: String, CodingKey {
            case fraction = "remaining_fraction"
            case amount = "remaining_amount"
            case reset = "reset_time"
            case countdown = "reset_in_seconds"
            case disabled
        }

        let fraction: Double?
        let amount: Double?
        let reset: String?
        let countdown: Double?
        let disabled: Bool?

        func resolvingReset(at date: Date, previous: Self?) -> Self {
            let time = reset ?? countdown.flatMap { seconds in seconds >= 0 ? Self.reset(from: date.addingTimeInterval(seconds), previous: previous?.reset) : nil }
            return Self(fraction: fraction, amount: amount, reset: time, countdown: nil, disabled: disabled)
        }

        private static func reset(from date: Date, previous: String?) -> String {
            let rounded = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded())
            let stable = previous.flatMap { text -> String? in
                switch Result(catching: { try Date.ISO8601FormatStyle().parse(text) }) {
                case .success(let prior) where abs(prior.timeIntervalSince(rounded)) <= 1: text
                default: nil
                }
            }
            return stable ?? rounded.ISO8601Format()
        }
    }

    // --- [PAYLOAD]

    enum CodingKeys: String, CodingKey {
        case email, quota
        case plan = "plan_tier"
    }

    let email: String?
    let plan: String?
    let quota: [String: Bucket]

    func update(from source: Source, at observedAt: Date, email: String, after snapshot: Snapshot?) -> Snapshot.Update? {
        let prior = snapshot?.samples?[source.pid].flatMap { sample in sample.started == source.started ? sample : nil }
        switch observedAt {
        case ..<(prior?.observedAt ?? .distantPast): return nil
        default:
            let priorQuota = prior?.quota ?? snapshot?.quota
            let buckets = Dictionary(uniqueKeysWithValues: quota.lazy.map { id, bucket in (id, bucket.resolvingReset(at: observedAt, previous: priorQuota?[id])) })
            let sample = Snapshot.Sample(started: source.started, observedAt: observedAt, plan: plan, quota: buckets)
            let repeated = prior?.plan == plan && prior?.quota == buckets
            let publishes = snapshot?.publishes(sample, email: email, repeated: repeated) ?? true
            return repeated && !publishes ? nil : Snapshot.Update(sample: sample, publishes: publishes)
        }
    }
}

private struct Source {
    let pid: pid_t
    let started: UInt64

    init?(pid: pid_t) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let read = pid > 1 ? unsafe proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) : 0
        switch (read, info.pbi_status) {
        case (size, let status) where status != SZOMB:
            self.pid = pid
            started = info.pbi_start_tvsec * USEC_PER_SEC + info.pbi_start_tvusec
        default: return nil
        }
    }
}

private struct Snapshot: Codable {
    // --- [SOURCES]

    struct Sample: Codable {
        let started: UInt64
        let observedAt: Date
        let plan: String?
        let quota: [String: Status.Bucket]
    }

    struct Update {
        let sample: Sample
        let publishes: Bool
    }

    // --- [PAYLOAD]

    enum CodingKeys: String, CodingKey {
        case email, quota, samples
        case plan = "plan_tier"
        case capturedAt = "captured_at"
    }

    let email: String
    let plan: String?
    let quota: [String: Status.Bucket]
    let capturedAt: Date
    let samples: [pid_t: Sample]?

    private static let observationSpacing: TimeInterval = 60

    func publishes(_ sample: Sample, email: String, repeated: Bool) -> Bool {
        switch sample.observedAt {
        case ..<capturedAt: false
        case _ where self.email == email && plan == sample.plan && quota == sample.quota: sample.observedAt.timeIntervalSince(capturedAt) >= Self.observationSpacing
        default: !repeated
        }
    }

    static func recording(_ update: Update, from source: Source, email: String, after previous: Self?) -> Self {
        let sample = update.sample
        let samples = (previous?.samples?.filter { pid, entry in pid != source.pid && Source(pid: pid)?.started == entry.started } ?? [:]).merging([source.pid: sample]) { _, current in current }
        return switch previous {
        case let previous? where !update.publishes: Self(email: previous.email, plan: previous.plan, quota: previous.quota, capturedAt: previous.capturedAt, samples: samples)
        default: Self(email: email, plan: sample.plan, quota: sample.quota, capturedAt: sample.observedAt, samples: samples)
        }
    }

    // --- [TRANSFER]

    static func read(in folder: FileDescriptor, named name: String, decoder: JSONDecoder) throws(CaptureError) -> Self? {
        switch unsafe openat(folder.rawValue, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) {
        case let handle where handle >= 0:
            let file = FileDescriptor(rawValue: handle)
            let data = try CaptureError.catching { try file.closeAfter { try FileHandle(fileDescriptor: handle, closeOnDealloc: false).readToEnd() } }
            return data.flatMap { payload in
                switch Result(catching: { try decoder.decode(Self.self, from: payload) }) {
                case .success(let snapshot): snapshot
                case .failure: nil
                }
            }
        default: return nil
        }
    }

    func write(in folder: FileDescriptor, named name: String) throws(CaptureError) {
        let encoded = try CaptureError.catching { try JSONEncoder().encode(self) }
        let temporary = ".\(UUID().uuidString)"
        switch unsafe openat(folder.rawValue, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR) {
        case let handle where handle >= 0:
            defer { _ = unsafe unlinkat(folder.rawValue, temporary, 0) }
            let output = FileDescriptor(rawValue: handle)
            try CaptureError.catching { try output.closeAfter { _ = try output.writeAll(encoded) } }
            switch unsafe renameat(folder.rawValue, temporary, folder.rawValue, name) {
            case 0: break
            default: throw .system(Errno(rawValue: errno))
            }
        default: throw .system(Errno(rawValue: errno))
        }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

private enum CaptureError: Error {
    case system(Errno)
    case decoding(DecodingError)
    case encoding(EncodingError)
    case foundation(NSError)

    static func catching<Value>(_ body: () throws(any Error) -> Value) throws(Self) -> Value {
        do { return try body() } catch {
            let failure: Self =
                switch error {
                case let failure as Self: failure
                case let code as Errno: .system(code)
                case let failure as DecodingError: .decoding(failure)
                case let failure as EncodingError: .encoding(failure)
                default: .foundation(error as NSError)
                }
            throw failure
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func capture(_ data: Data, from source: Source, at observedAt: Date, under directory: URL) throws(CaptureError) {
    let decoder = JSONDecoder()
    let status = try CaptureError.catching { try decoder.decode(Status.self, from: data) }
    switch status.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case let email? where !email.isEmpty && !status.quota.isEmpty:
        let account = SHA256.hash(data: Data(email.utf8)).map { byte in String(byte >> 4, radix: 16) + String(byte & 0x0F, radix: 16) }.joined()
        let folder = FilePath(directory.appending(path: account, directoryHint: .isDirectory).path(percentEncoded: false))
        let descriptor = try CaptureError.catching { try FileDescriptor.open(folder, .readOnly, options: [.directory, .closeOnExec, .noFollow]) }
        try CaptureError.catching {
            try descriptor.closeAfter {
                let name = "status.json"
                let previous = try Snapshot.read(in: descriptor, named: name, decoder: decoder)
                switch status.update(from: source, at: observedAt, email: email, after: previous) {
                case .some where flock(descriptor.rawValue, LOCK_EX) == 0:
                    let current = try Snapshot.read(in: descriptor, named: name, decoder: decoder)
                    switch status.update(from: source, at: observedAt, email: email, after: current) {
                    case let update?: try Snapshot.recording(update, from: source, email: email, after: current).write(in: descriptor, named: name)
                    case nil: break
                    }
                default: break
                }
            }
        }
    default: break
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@main private enum AntigravityCapture {
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        let directory: String
        let output: FileDescriptor?
        switch (arguments.count, arguments.first, arguments.last) {
        case (1, _, let target?): (directory, output) = (target, nil)
        case (2, "--pass-through", let target?): (directory, output) = (target, .standardOutput)
        default: return
        }
        let observedAt = Date.now
        let source = ProcessInfo.processInfo.environment["RELAY_ANTIGRAVITY_PID"].flatMap(pid_t.init).flatMap(Source.init(pid:))
        let data: Data
        switch Result(catching: { try FileHandle.standardInput.readToEnd() ?? Data() }) {
        case .success(let payload): data = payload
        case .failure: return
        }
        switch output {
        case let output?:
            _ = signal(SIGPIPE, SIG_IGN)
            _ = Result(catching: { try output.writeAll(data) })
        case nil: break
        }
        switch source {
        case let source?: _ = Result(catching: { () throws(CaptureError) in try capture(data, from: source, at: observedAt, under: URL(filePath: directory, directoryHint: .isDirectory)) })
        case nil: break
        }
    }
}
