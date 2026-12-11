package import Errors
internal import AppKit
package import Applications
internal import CasePaths
internal import CasePathsCore
internal import CoreGraphics
package import Diagnostics
internal import Encoding
package import Foundation
package import Host
package import Processes
internal import Subprocess
package import System
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct Space: Encodable, Hashable, Sendable {
    let id: UInt64
    let type: UInt32
    let shown: Bool
    let display: UUID?

    init(_ record: SpaceRecord, display: UUID?) {
        id = record.id
        type = record.rawType
        shown = record.isOrderedIn
        self.display = display
    }
}

@CasePathable
package enum InstanceState: Equatable, Encodable, Sendable {
    // --- [TYPES]

    package struct Activity: Equatable, Sendable {
        @CasePathable
        @TaggedEncodable
        enum Status: Equatable, Sendable {
            case launching
            case responding
            case unresponsive(thread: MainThread.Status)

            var isIdle: Bool {
                switch self {
                    case .launching: false
                    case .responding, .unresponsive: true
                }
            }
        }

        let status: Status
        let active: Bool
        var windows: [Window]
        let usage: Result<ResourceUsage.Interval, Errno>?
        var statusItems: Result<Int, DomainError<AutomationReason>>?

        var prompting: [Window] { windows.filter(\.prompting) }
        package var isLaunching: Bool { status == .launching }
    }

    struct Window: Encodable, Equatable, Sendable, CustomStringConvertible {
        // --- [PROPERTIES]

        private enum CodingKeys: CodingKey {
            case number, title, frame, onScreen, minimized, spaces, container, kind, document, prompting, presented
        }

        let owner: pid_t
        let number: CGWindowID
        let title: String?
        let frame: CGRect
        let layer: CGWindowLevel
        let parent: CGWindowID?
        let spaces: [Space]
        let onScreen: Bool
        var minimized: Bool
        let shared: Bool
        var remote: CGWindowID?
        var container: Int?
        var kind: Container.Kind?
        var document: URL?
        var prompting: Bool = false
        var presented: Bool

        var hidden: Bool { !onScreen && spaces.contains(where: \.shown) }

        var description: String {
            title.map { title in "window \(AttributeValue.Scalar.text(title))" }
                ?? "window \(SIMD2(frame.minX, frame.minY).coordinates)"
        }

        // --- [INITIALIZATION]

        init(
            owner: pid_t,
            number: CGWindowID,
            frame: CGRect,
            layer: CGWindowLevel,
            onScreen: Bool,
            title: String? = nil,
            parent: CGWindowID? = nil,
            spaces: [Space] = [],
            minimized: Bool = false,
            shared: Bool = false,
        ) {
            self.owner = owner
            self.number = number
            self.title = title
            self.frame = frame
            self.layer = layer
            self.parent = parent
            self.spaces = spaces
            self.onScreen = onScreen
            self.minimized = minimized
            self.shared = shared
            self.presented = onScreen
        }
    }

    package struct Termination: Equatable, Sendable {
        let exit: ProcessExit
        let report: Result<CrashReport, DomainError<DiagnosticReason>>?
    }

    // --- [CASES]

    case running(Activity)
    case failed(failure: DomainError<AutomationReason>)
    case exited(termination: Termination)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    package struct Snapshot: Encodable, Sendable {
        let instance: ProcessInstance
        let identifier: String
        let name: String?
        let url: URL
        let language: String?
        let launchDate: Date?
        let usage: EncodedResult<ResourceUsage>?
        let powerAssertions: EncodedResult<[String: [String]]>?
        let state: InstanceState
        let listeningPorts: EncodedResult<[in_port_t]>

        package init(
            _ instance: RunningApplication,
            state: InstanceState,
            language: Locale.Language? = nil,
            usage: Result<ResourceUsage, Errno>? = nil,
            powerAssertions: Result<[String: [String]], DomainError<HostReason>>? = nil,
            listeningPorts: Result<[in_port_t], Errno>? = nil,
        ) throws(DomainError<AutomationReason>) {
            let subject = "process \(instance.process.pid)"
            guard let bundle = instance.application.bundleURL, bundle != instance.executableURL, let url = instance.bundleURL else {
                throw DomainError<AutomationReason>(subject: "bundle path of \(subject)", reason: .absent)
            }
            guard let identifier = instance.bundleIdentifier else {
                throw DomainError<AutomationReason>(subject: "bundle identifier of \(subject)", reason: .absent)
            }
            let ports: Result<[in_port_t], Errno> =
                listeningPorts
                ?? (state.is(\.running)
                    ? Result { () throws(Errno) -> [in_port_t] in try instance.process.listeningPorts() }
                    : .success([]))
            self.instance = instance.process
            self.identifier = identifier
            name = instance.localizedName
            self.url = url
            self.language = language?.minimalIdentifier
            launchDate = instance.launchDate
            self.usage = usage.map(EncodedResult.init)
            self.powerAssertions = powerAssertions.map(EncodedResult.init)
            self.state = state
            self.listeningPorts = EncodedResult(ports)
        }
    }

    var bundlePathURL: URL? {
        guard let bundle = application.bundleURL, bundle != application.executableURL else { return nil }
        return bundleURL
    }
}

extension InstanceState.Termination: Encodable {
    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case status, signal, unread, failure, detail, reportPending, report
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        let detail: [ProcessExit.Detail] =
            switch exit {
                case .exited(_, let detail), .statusWithheld(let detail): detail
                case .unobserved: []
            }
        let (tag, field, value): (CodingKeys, CodingKeys, any Encodable) =
            switch exit {
                case .exited(.exited(let code), _), .unobserved(.some(.exited(let code))): (.status, .status, code)
                case .exited(.signaled(let signal), _), .unobserved(.some(.signaled(let signal))): (.signal, .signal, signal)
                case .statusWithheld: (.unread, .failure, EncodedError(error: DomainError<AutomationReason>(subject: "exit status", reason: .refused), search: .nest))
                case .unobserved(nil): (.unread, .failure, EncodedError(error: DomainError<AutomationReason>(subject: "exit status", reason: .absent), search: .nest))
            }
        try fields.encode(tag.rawValue, forKey: .tag)
        try fields.encode(value, forKey: field)
        if !detail.isEmpty { try fields.encode(detail, forKey: .detail) }
        let pending: Bool? = report == nil && exit.producesReport != false ? true : nil
        let encodedReport: EncodedResult<CrashReport>? = report.map { result in EncodedResult(result) }
        try fields.encodeIfPresent(encodedReport, forKey: .report)
        try fields.encodeIfPresent(pending, forKey: .reportPending)
    }
}

extension InstanceState.Activity: Encodable {
    private enum CodingKeys: CodingKey {
        case status, active, windows, usage, statusItems
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(status, forKey: .status)
        try fields.encode(active, forKey: .active)
        try fields.encode(windows, forKey: .windows)
        let encodedUsage: EncodedResult<ResourceUsage.Interval>? = usage.map { result in EncodedResult(result) }
        let encodedStatusItems: EncodedResult<Int>? = statusItems.map { result in EncodedResult(result) }
        try fields.encodeIfPresent(encodedUsage, forKey: .usage)
        try fields.encodeIfPresent(encodedStatusItems, forKey: .statusItems)
    }
}

extension InstanceState {
    // --- [ENCODING]

    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case failure, termination
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
            case .running(let activity):
                try fields.encode("running", forKey: .tag)
                try encoder.encodeTaggedPayload(activity)
            case .failed(let failure):
                try fields.encode("failed", forKey: .tag)
                try fields.encode(EncodedError(error: failure, search: .nest), forKey: .failure)
            case .exited(let termination):
                try fields.encode("exited", forKey: .tag)
                try fields.encode(termination, forKey: .termination)
        }
    }
}
