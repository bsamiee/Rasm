internal import Algorithms
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Files
package import Foundation
package import Processes
internal import System
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

package struct CrashReport: Encodable, Hashable, Sendable {
    package struct Configuration: Equatable, Sendable {
        package static let defaultHeaderScanLimit = 1 << 14
        package static let defaultWaitTimeout: Duration = .seconds(60)

        package var headerScanLimit: Int
        package var waitTimeout: Duration

        package init(headerScanLimit: Int = Self.defaultHeaderScanLimit, waitTimeout: Duration = Self.defaultWaitTimeout) {
            self.headerScanLimit = max(1, headerScanLimit)
            self.waitTimeout = max(.zero, waitTimeout)
        }
    }

    package enum Kind: String, Encodable, Sendable {
        case crash
        case hang
        case diag
        case spin
    }

    package struct Exception: Codable, Hashable, Sendable {
        package let type: String
        package let signal: String?
        package let subtype: String?
        package let message: String?
        package let rawCodes: [mach_exception_data_type_t]?
    }

    package struct Termination: Codable, Hashable, Sendable {
        package let namespace: String
        package let code: UInt64?
        package let indicator: String?
        package let byProc: String?
        package let reasons: [String]?
        package let details: [String]?
    }

    package struct Frame: Encodable, Hashable, Sendable {
        package let image: String?
        package let imageOffset: UInt64
        package let symbol: String?
        package let symbolLocation: UInt64?
    }

    private enum Field: String, CodingKey {
        case command = "Command"
        case path = "Path"
        case identifier = "Identifier"
        case event = "Event"
        case pid = "PID"
        case dateTime = "Date/Time"
    }

    private struct Header: Decodable {
        enum CodingKeys: String, CodingKey {
            case bugType = "bug_type"
            case bundleID
        }

        let bugType: String
        let bundleID: String?
    }

    private struct Body: Decodable {
        struct Thread: Decodable {
            enum CodingKeys: CodingKey {
                case triggered
                case frames
            }

            struct Frame: Decodable {
                let imageIndex: Int
                let imageOffset: UInt64
                let symbol: String?
                let symbolLocation: UInt64?
            }

            let frames: [Frame]?

            init(from decoder: any Decoder) throws(DecodingError) {
                frames = try DecodingError.converting(at: decoder.codingPath) {
                    let fields = try decoder.container(keyedBy: CodingKeys.self)
                    return try fields.decodeIfPresent(Bool.self, forKey: .triggered) == true ? fields.decode([Frame].self, forKey: .frames) : nil
                }
            }
        }

        struct Image: Decodable { let name: String? }

        let pid: pid_t
        let captureTime: Date
        let isSimulated: Int?
        let procName: String?
        let procPath: String?
        let procLaunch: Date?
        let coalitionName: String?
        let bundleInfo: [String: String]?
        let exception: Exception?
        let termination: Termination?
        let asi: [String: [String]]?
        let vmRegionInfo: String?
        let threads: [Thread]?
        let usedImages: [Image]?
    }

    package static let directories: [URL] = FileManager.default.urls(for: .libraryDirectory, in: [.userDomainMask, .localDomainMask]).map { library in
        library.appending(components: "Logs", "DiagnosticReports", directoryHint: .isDirectory)
    }

    private static let analyticsReport = UTType("com.apple.ips")
    private static let decoder = JSONDecoder(dateDecodingStrategy: .custom { decoder in try Self.date(decoder.singleValueContainer().decode(String.self), at: decoder.codingPath) })
    private static let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isHiddenKey]
    private static let dateTime = Date.ISO8601FormatStyle(dateTimeSeparator: .space)
    private static let launchResolutionInMicroseconds: UInt64 = 100

    package let url: URL
    package let kind: Kind
    package let date: Date
    package let pid: pid_t
    package let launched: Date?
    package let name: String?
    package let executable: String?
    package let coalition: String?
    package let bundleIdentifier: String?
    package let event: String?
    package let exception: Exception?
    package let termination: Termination?
    package let applicationSpecificInformation: [String: [String]]?
    package let virtualMemoryRegionInfo: String?
    package let faultingThread: [Frame]?
}

extension CrashReport {

    // --- [DECODING]

    package init?(_ file: URL, headerScanLimit: Int = Configuration.defaultHeaderScanLimit) throws(HostingError) {
        switch try HostingError.catching(
            at: file, { try file.ifPresent({ try Data(contentsOf: file, options: .mappedIfSafe) }).flatMap({ data in try Self.decode(data, from: file, headerScanLimit: headerScanLimit) }) })
        {
        case let report?: self = report
        case nil: return nil
        }
    }

    private static func decode(_ data: Data, from file: URL, headerScanLimit: Int) throws(DecodingError) -> Self? {
        let extensionName = file.pathExtension
        switch (UTType(filenameExtension: extensionName), Kind(rawValue: extensionName)) {
        case (let type?, _) where type == Self.analyticsReport:
            let end = data.firstIndex(of: UInt8(ascii: "\n")) ?? data.endIndex
            let header = try DecodingError.converting(at: []) { try decoder.decode(Header.self, from: data[..<end]) }
            let payload = try DecodingError.converting(at: []) { try header.bugType == "309" ? decoder.decode(Body.self, from: data[end...].dropFirst()) : nil }
            return try payload.flatMap { body throws(DecodingError) -> Self? in
                let bundleIdentifier = body.bundleInfo?[kCFBundleIdentifierKey as String]
                let images = body.usedImages ?? []
                return switch ((body.isSimulated ?? 0) == 0, header.bundleID == nil || bundleIdentifier == nil || header.bundleID == bundleIdentifier) {
                case (false, _): nil
                case (true, false): throw .dataCorrupted(.init(codingPath: [Header.CodingKeys.bundleID], debugDescription: "Conflicting bundle identifiers"))
                case (true, true):
                    Self(
                        url: file, kind: .crash, date: body.captureTime, pid: body.pid, launched: body.procLaunch, name: body.procName, executable: body.procPath, coalition: body.coalitionName,
                        bundleIdentifier: bundleIdentifier ?? header.bundleID, event: nil, exception: body.exception, termination: body.termination, applicationSpecificInformation: body.asi,
                        virtualMemoryRegionInfo: body.vmRegionInfo,
                        faultingThread: body.threads?.firstNonNil(\.frames)?.map { frame in
                            Frame(
                                image: images.indices.contains(frame.imageIndex) ? images[frame.imageIndex].name : nil, imageOffset: frame.imageOffset, symbol: frame.symbol,
                                symbolLocation: frame.symbolLocation)
                        })
                }
            }
        case (_, let kind?) where kind != .crash:
            let lines = String(decoding: data.prefix(max(1, headerScanLimit)), as: UTF8.self).matches(of: /^([^:\n]+):[ \t]*(.*)$/.anchorsMatchLineEndings())
            let fields = Dictionary(lines.compactMap { line in Field(rawValue: String(line.output.1)).map { field in (field, String(line.output.2)) } }, uniquingKeysWith: { first, _ in first })
            switch (fields[.pid], fields[.dateTime]) {
            case (nil, _): throw DecodingError.keyNotFound(Field.pid, .init(codingPath: [], debugDescription: "Missing process identifier"))
            case (_, nil): throw DecodingError.keyNotFound(Field.dateTime, .init(codingPath: [], debugDescription: "Missing capture time"))
            case (let process?, let captured?):
                let pid =
                    switch pid_t(process) {
                    case let id?: id
                    case nil: throw DecodingError.dataCorrupted(.init(codingPath: [Field.pid], debugDescription: "\(process) is not a process id"))
                    }
                let date = try Self.date(captured, at: [Field.dateTime])
                return Self(
                    url: file, kind: kind, date: date, pid: pid, launched: nil, name: fields[.command], executable: fields[.path], coalition: nil, bundleIdentifier: fields[.identifier],
                    event: fields[.event], exception: nil, termination: nil, applicationSpecificInformation: nil, virtualMemoryRegionInfo: nil, faultingThread: nil)
            }
        default: return nil
        }
    }

    private static func read(_ file: URL, since earliest: Date, headerScanLimit: Int) -> Result<Self, HostingError>? {
        switch Result(catching: { () throws(HostingError) in try Self(file, headerScanLimit: headerScanLimit) }) {
        case .success(let report?) where report.date >= earliest: .success(report)
        case .success: nil
        case .failure(let failure): .failure(failure)
        }
    }

    private static func date(_ text: String, at path: [any CodingKey]) throws(DecodingError) -> Date {
        switch text.wholeMatch(of: dateTime)?.output {
        case let date?: date
        case nil: throw .dataCorrupted(.init(codingPath: path, debugDescription: "Invalid diagnostic timestamp"))
        }
    }

    // --- [MATCHING]

    package func isWritten(by process: ProcessInstance) -> Bool {
        let time = UInt64(exactly: ((launched ?? date).timeIntervalSince1970 * TimeInterval(USEC_PER_SEC)).rounded())
        return switch (pid == process.pid ? time : nil, launched, kind) {
        case (nil, _, _): false
        case (let time?, .some, _): max(time, process.started) - min(time, process.started) < Self.launchResolutionInMicroseconds
        case (_?, nil, .crash): false
        case (let time?, nil, _): time >= process.started
        }
    }

    package func isWritten(by bundle: Bundle) -> Bool {
        switch (executable.map(FilePath.init(_:)), bundle.executablePath.map(FilePath.init(_:))) {
        case (let reported?, let path?) where reported.isAbsolute && path.isAbsolute:
            let matchesIdentifier = bundleIdentifier == bundle.bundleIdentifier
            let reportedComponents = reported.components
            switch reportedComponents.firstIndex(of: "*") {
            case let marker?:
                let prefix = reportedComponents[..<marker]
                let suffix = reportedComponents[reportedComponents.index(after: marker)...]
                let components = path.components
                let anonymizesHome = prefix.starts(with: ["Users", "USER"]) && components.first == "Users"
                let matchesPrefix = anonymizesHome ? components.dropFirst(2).starts(with: prefix.dropFirst(2)) : components.starts(with: prefix)
                return bundleIdentifier != nil && matchesIdentifier && !suffix.isEmpty && components.count >= reportedComponents.count && matchesPrefix && path.ends(with: FilePath(root: nil, suffix))
            case nil: return reported == path && (bundleIdentifier == nil || matchesIdentifier)
            }
        default: return false
        }
    }

    // --- [HISTORY]

    package static func reports(
        since earliest: Date = .distantPast, modifiedSince modification: Date? = nil, limit: Int = .max, in directories: [URL] = directories, configuration: Configuration = .init(),
        where matching: (Self) -> Bool
    ) -> (reports: [Self], failures: [HostingError]) {
        let listed = directories.map { directory in list(directory, since: modification ?? earliest) }
        let reads = listed.flatMap(\.files).compactMap { file in read(file.url, since: earliest, headerScanLimit: configuration.headerScanLimit) }
        let reports = reads.compactMap { result in result[case: \.success] }.filter(matching).min(count: max(limit, 0)) { first, second in first.date > second.date }
        let failures = listed.flatMap(\.failures) + reads.compactMap { result in result[case: \.failure] }
        return (reports, failures)
    }

    private static func list(_ directory: URL, since earliest: Date) -> (files: [(url: URL, modified: Date)], failures: [HostingError]) {
        let listed = Result { () throws(HostingError) in
            try HostingError.catching(at: directory) { try directory.ifPresent { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) } ?? [] }
        }
        return switch listed {
        case .success(let entries): modified(entries, since: earliest)
        case .failure(let failure): ([], [failure])
        }
    }

    private static func modified(_ entries: some Sequence<URL>, since earliest: Date) -> (files: [(url: URL, modified: Date)], failures: [HostingError]) {
        let items = entries.map { url -> (file: (url: URL, modified: Date)?, failure: HostingError?) in
            do throws(HostingError) {
                let metadata = try HostingError.catching(at: url) { try url.ifPresent { try url.resourceValues(forKeys: keys) } }
                let file = metadata.flatMap { values -> (URL, Date)? in
                    let date = values.contentModificationDate ?? .distantPast
                    return values.isRegularFile == true && values.isHidden == false && date >= earliest ? (url, date) : nil
                }
                return (file, nil)
            } catch { return (nil, error) }
        }
        return (items.compactMap(\.file), items.compactMap(\.failure))
    }

    // --- [STREAM]

    package static func written(since earliest: Date, in directory: URL = directories[0], configuration: Configuration = .init()) -> some AsyncSequence<Result<Self, HostingError>, Never> & Sendable {
        let initial: (read: [URL: Date], found: [Result<Self, HostingError>]) = ([:], [])
        let folder = directory.filePath
        let written: FileEvent.Flags = [.itemCreated, .itemRenamed, .itemModified]
        let direct: @Sendable (FileEvent) -> Bool = { event in event.flags.contains(.itemIsFile) && !event.flags.isDisjoint(with: written) && event.url.filePath.removingLastComponent() == folder }
        let headerScanLimit = configuration.headerScanLimit
        return FileEvent.events(of: [directory]).results().reductions(into: initial) { held, change in
            let listed: (files: [(url: URL, modified: Date)], failures: [HostingError]) =
                switch change {
                case .success(.resumed): ([], [])
                case .success(.fresh): list(directory, since: earliest)
                case .success(.events(let batch, _)) where batch.contains(where: \.mustScanSubDirs): list(directory, since: earliest)
                case .success(.events(let batch, _)): modified(Set(batch.filter(direct).map(\.url)), since: earliest)
                case .failure(let failure): ([], [HostingError(.file(failure))])
                }
            let observed = listed.files.compactMap { file in
                let result = held.read[file.url] == file.modified ? nil : read(file.url, since: earliest, headerScanLimit: headerScanLimit)
                return result.map { (file: file, result: $0) }
            }
            let versions = observed.compactMap { entry in entry.result[case: \.success].map { _ in (entry.file.url, entry.file.modified) } }
            held.read.merge(versions) { _, latest in latest }
            held.found = listed.failures.map(Result<Self, HostingError>.failure) + observed.map(\.result)
        }.flatMap(\.found.async)
    }

    package static func first(
        writtenBy process: ProcessInstance, since launch: Date, within limit: Duration = Configuration.defaultWaitTimeout, in directory: URL = directories[0], configuration: Configuration = .init(),
        clock: some Clock<Duration> = ContinuousClock()
    ) async throws(HostingError) -> Self {
        let report = try await Task.withDeadline(clock.now.advanced(by: limit), clock: clock) { () async throws(HostingError) in
            let exhaustion: [Result<Self, HostingError>?] = [nil]
            let reports = chain(written(since: launch, in: directory, configuration: configuration).map(Optional.some), exhaustion.async)
            let stopped = HostingError(.cancelled)
            let initial: (failure: HostingError?, result: Result<Self, HostingError>?) = (nil, nil)
            let last = await reports.reductions(initial) { previous, found in
                switch found {
                case .success(let report) where report.kind == .crash && report.isWritten(by: process): (previous.failure, .success(report))
                case .success: previous
                case .failure(let failure): (failure, nil)
                case nil: (nil, .failure(Task.isCancelled ? stopped : previous.failure ?? stopped))
                }
            }.first { $0.result != nil }
            return try (last?.result ?? .failure(stopped)).get()
        }
        return switch report {
        case let report?: report
        case nil: throw HostingError(.timedOut(limit))
        }
    }
}
