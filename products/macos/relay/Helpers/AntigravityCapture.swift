import CryptoKit
import Darwin
import Foundation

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
            let time: String? =
                if let reset {
                    reset
                } else if let countdown, countdown >= 0 {
                    Self.reset(from: date.addingTimeInterval(countdown), previous: previous?.reset)
                } else {
                    nil
                }
            return Self(fraction: fraction, amount: amount, reset: time, countdown: nil, disabled: disabled)
        }

        private static func reset(from date: Date, previous: String?) -> String {
            let rounded = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded())
            if let previous, let prior = try? Date.ISO8601FormatStyle().parse(previous), abs(prior.timeIntervalSince(rounded)) <= 1 {
                return previous
            }
            return rounded.ISO8601Format()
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
        guard prior?.observedAt ?? .distantPast <= observedAt else { return nil }
        let priorQuota = prior?.quota ?? snapshot?.quota
        let buckets = Dictionary(uniqueKeysWithValues: quota.lazy.map { id, bucket in (id, bucket.resolvingReset(at: observedAt, previous: priorQuota?[id])) })
        let sample = Snapshot.Sample(started: source.started, observedAt: observedAt, plan: plan, quota: buckets)
        let repeated = prior?.plan == plan && prior?.quota == buckets
        let publishes = snapshot?.publishes(sample, email: email, repeated: repeated) ?? true
        guard !repeated || publishes else { return nil }
        return Snapshot.Update(sample: sample, publishes: publishes)
    }
}

private struct Source {
    let pid: pid_t
    let started: UInt64

    init?(pid: pid_t) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, unsafe proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != SZOMB else { return nil }
        self.pid = pid
        started = info.pbi_start_tvsec * USEC_PER_SEC + info.pbi_start_tvusec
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
        guard sample.observedAt >= capturedAt else { return false }
        if self.email == email, plan == sample.plan, quota == sample.quota {
            return sample.observedAt.timeIntervalSince(capturedAt) >= Self.observationSpacing
        }
        return !repeated
    }

    static func recording(_ update: Update, from source: Source, email: String, after previous: Self?) -> Self {
        let sample = update.sample
        var samples = previous?.samples?.filter { pid, entry in pid != source.pid && Source(pid: pid)?.started == entry.started } ?? [:]
        samples[source.pid] = sample
        if let previous, !update.publishes {
            return Self(email: previous.email, plan: previous.plan, quota: previous.quota, capturedAt: previous.capturedAt, samples: samples)
        }
        return Self(email: email, plan: sample.plan, quota: sample.quota, capturedAt: sample.observedAt, samples: samples)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func readSnapshot(in folder: Int32, named name: String, decoder: JSONDecoder) throws -> Snapshot? {
    let descriptor = unsafe openat(folder, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    let data = try file.readToEnd() ?? Data()
    return try? decoder.decode(Snapshot.self, from: data)
}

private func capture(_ data: Data, from source: Source, at observedAt: Date, under directory: URL) throws {
    let decoder = JSONDecoder()
    guard let status = try? decoder.decode(Status.self, from: data), !status.quota.isEmpty,
        let email = status.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !email.isEmpty
    else { return }
    let account = SHA256.hash(data: Data(email.utf8)).map { byte in String(byte >> 4, radix: 16) + String(byte & 0x0F, radix: 16) }.joined()
    let folder = directory.appending(path: account, directoryHint: .isDirectory).path(percentEncoded: false)
    let descriptor = unsafe open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { return }
    defer { _ = close(descriptor) }

    let name = "status.json"
    let previous = try readSnapshot(in: descriptor, named: name, decoder: decoder)
    guard status.update(from: source, at: observedAt, email: email, after: previous) != nil, flock(descriptor, LOCK_EX) == 0 else { return }
    let current = try readSnapshot(in: descriptor, named: name, decoder: decoder)
    guard let update = status.update(from: source, at: observedAt, email: email, after: current) else { return }
    let snapshot = Snapshot.recording(update, from: source, email: email, after: current)
    let encoded = try JSONEncoder().encode(snapshot)
    let temporary = ".\(UUID().uuidString)"
    let output = unsafe openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard output >= 0 else { return }
    defer { _ = unsafe unlinkat(descriptor, temporary, 0) }
    let file = FileHandle(fileDescriptor: output, closeOnDealloc: true)
    try file.write(contentsOf: encoded)
    try file.close()
    _ = unsafe renameat(descriptor, temporary, descriptor, name)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@main
private enum AntigravityCapture {
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        guard let directory = arguments.last, arguments.count == 1 || arguments.count == 2 && arguments.first == "--pass-through" else { return }
        let observedAt = Date.now
        let source = ProcessInfo.processInfo.environment["RELAY_ANTIGRAVITY_PID"].flatMap(pid_t.init).flatMap(Source.init(pid:))
        guard let data = try? FileHandle.standardInput.readToEnd() else { return }
        if arguments.count == 2 {
            _ = signal(SIGPIPE, SIG_IGN)
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
        if let source { try? capture(data, from: source, at: observedAt, under: URL(filePath: directory, directoryHint: .isDirectory)) }
    }
}
