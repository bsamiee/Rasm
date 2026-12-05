import AppKit
import AppleEvents
import AsyncAlgorithms
import Automation
import CasePathsCore
import Diagnostics
import Encoding
import Host
import OrderedCollections
import Processes
import RPC
import System

// --- [MODELS] --------------------------------------------------------------------------

enum AutomationRequest: Decodable, Sendable {
    struct Application: Decodable, Sendable {
        let url: URL
        let instance: ProcessInstance?
    }

    case subscribe
    case installations(name: String)
    case installation(url: URL)
    case pasteboard(content: Bool)
    case watch(instance: ProcessInstance, mode: ApplicationSession.ObservationMode)
    case release(instance: ProcessInstance)
    case interface(instance: ProcessInstance, scope: InterfaceTree.ReadScope, known: InterfaceTree.CachedContainers?)
    case intern(instance: ProcessInstance, locators: [Locator])
    case installationsOpening(document: URL)
    case launch(url: URL, documents: [URL], arguments: [String], environment: [String: String], new: Bool, opening: [String: AppleEventValue])
    case act(instance: ProcessInstance, steps: [ActionStep], record: RecordingOptions?)
    case activate(instance: ProcessInstance)
    case quit(instance: ProcessInstance, mode: ApplicationSession.QuitMode)
    case dictionary(url: URL)
    case execute(instance: ProcessInstance, arguments: [String: AppleEventValue])
    case capture(instance: ProcessInstance, source: CaptureSource, longestSide: LongestSide?, mode: CaptureMode)
    case scale(image: Data, longestSide: LongestSide)
    case diagnostics(application: Application?, folders: [LogFolder], since: Double?, limit: UInt, find: String?)
}

private enum Pushed: CaseTagged, Sendable {
    case installations(Installation.Listing)
    case instances(read: EncodedResult<[InstanceSnapshot]>)
    case changed(read: EncodedResult<InstanceEvent>)
    case observed(ApplicationSession.SessionSnapshot)
    case session(read: EncodedResult<LoginSession>)
    case pressure(read: EncodedResult<SystemPressure>)
}

private struct ExecuteResult: Encodable, Sendable {
    let reply: AppleEventValue
    let written: EncodedResult<[URL]>
    let released: ApplicationFailure?
}

private struct QuitResult: Encodable, Sendable {
    let state: InstanceState
    let released: ApplicationFailure?
}

private struct CaptureResult<Frame: Encodable & Sendable>: Encodable, Sendable {
    let frames: [EncodedResult<Frame>]
    let restored: ApplicationFailure?
}

private struct Scaled: Encodable, Sendable {
    let png: Data
    let width: Int
    let height: Int
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AutomationRequest {
    func perform(matching: @escaping @Sendable () -> NSPredicate, dictionaries: ScriptingDictionaries, sessions: SessionRegistry) async throws -> RPCServer.Response {
        let predicate = matching()
        switch self {
            case .subscribe:
                let claimed: @Sendable (NSRunningApplication) -> Bool = { application in
                    matching().evaluate(bundleIdentifier: application.bundleIdentifier, displayName: application.localizedName, bundle: application.bundleURL)
                }
                let listings = await Installation.search(predicate, in: FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask)).map(Pushed.installations)
                let followed = sessions.updates(for: claimed)
                let instances = sessions.states(of: claimed, following: followed).map { (states: Result<OrderedDictionary<Instance, SessionRegistry.TrackedState>, ApplicationFailure>) -> Pushed in
                    let snapshots = Result { () throws(ApplicationFailure) -> [InstanceSnapshot] in
                        try states.get()
                            .map { (entry: (key: Instance, value: SessionRegistry.TrackedState)) -> Result<InstanceSnapshot, ApplicationFailure> in
                                Result { () throws(ApplicationFailure) in try InstanceSnapshot(entry.key, state: entry.value.state, language: entry.value.language) }
                            }
                            .filter { (snapshot: Result<InstanceSnapshot, ApplicationFailure>) -> Bool in snapshot[case: \.failure]?.reason != .absent }
                            .map { (snapshot: Result<InstanceSnapshot, ApplicationFailure>) throws(ApplicationFailure) -> InstanceSnapshot in try snapshot.get() }
                    }
                    return Pushed.instances(read: EncodedResult(snapshots))
                }
                let changes = sessions.events(from: followed).compactMap { (event: Result<InstanceEvent, ApplicationFailure>) -> Pushed? in
                    switch event.map(\.isPushed) {
                        case .success(false): nil
                        case .success(true), .failure: .changed(read: EncodedResult(event))
                    }
                }
                let reads = sessions.observations(from: followed).map(Pushed.observed)
                let loginSessions = LoginSession.changes(from: sessions).map { session in Pushed.session(read: EncodedResult(session)) }
                let pushed = merge(merge(listings, instances, changes), merge(reads, loginSessions))
                do throws(HostFailure) {
                    let pressures = try SystemPressure.changes().map { (pressure: Result<SystemPressure, HostFailure>) -> Pushed in .pressure(read: EncodedResult(pressure)) }
                    return .stream(merge(pushed, pressures).map(\.self))
                } catch {
                    return .stream(chain([Pushed.pressure(read: EncodedResult(Result<SystemPressure, HostFailure>.failure(error)))].async, pushed).map(\.self))
                }
            case .installations(let name):
                let named = NSPredicate(format: "%K CONTAINS[cd] %@ OR %K CONTAINS[cd] %@", NSMetadataItemDisplayNameKey, name, NSMetadataItemFSNameKey, name)
                return await .value(Installation.search(NSCompoundPredicate(andPredicateWithSubpredicates: [predicate, named]), in: []).first { _ in true })
            case .installation(let url):
                return try .value(Installation(at: url, matching: predicate))
            case .pasteboard(let content):
                return try await .value(Pasteboard(.general, reading: content))
            case .watch(let process, let mode):
                let session = try await sessions.resolve(process, matching: matching)
                switch mode {
                    case .passive: await session.setPassive()
                    case .active: await session.setActive()
                }
                let usage = Result { () throws(Errno) in try ResourceUsage(of: process) }
                let powerAssertions = Result { () throws(HostFailure) in try SystemSleep.assertions(of: process) }
                return try await .value(InstanceSnapshot(session.instance, state: session.current, language: session.language, usage: usage, powerAssertions: powerAssertions))
            case .release(let process):
                await sessions.release(process)
                return .value(nil)
            case .interface(let process, let scope, let known):
                return try await .value(sessions.resolve(process, matching: matching).interface(scope, known: known))
            case .intern(let process, let locators):
                return try await .value(sessions.resolve(process, matching: matching).intern(locators))
            case .installationsOpening(let document):
                return try await .value(Installation.opening(document, matching: predicate))
            case .launch(let url, let documents, let arguments, let environment, let new, let opening):
                return try .stream(
                    NSWorkspace.shared.launchEvents(
                        Installation(at: url, matching: predicate),
                        in: dictionaries,
                        sessions: sessions,
                        opening: documents,
                        with: opening,
                        arguments: arguments,
                        environment: environment,
                        newInstance: new,
                    )
                    .map(\.self)
                )
            case .act(let process, let steps, let record):
                return try await .value(sessions.resolve(process, matching: matching).perform(steps: steps, record: record))
            case .activate(let process):
                return try await .value(sessions.resolve(process, matching: matching).activate())
            case .quit(let process, let mode):
                let result = try await sessions.resolve(process, matching: matching).quit(mode, dictionaries: dictionaries)
                return .value(QuitResult(state: result.state, released: result.released))
            case .dictionary(let url):
                return try await .value(dictionaries.dictionary(of: Installation(at: url, matching: predicate)))
            case .execute(let process, let arguments):
                let result = try await sessions.resolve(process, matching: matching).execute(arguments: arguments, dictionaries: dictionaries)
                return .value(ExecuteResult(reply: result.reply, written: EncodedResult(result.written), released: result.released))
            case .capture(let process, let source, let longestSide, .still(let annotations, let text)):
                let session = try await sessions.resolve(process, matching: matching)
                try LoginSession.require("capture")
                let captured = try await session.capture(source, longestSide: longestSide, annotations: annotations, recognizeText: text)
                return .value(CaptureResult(frames: captured.frames.map(EncodedResult.init), restored: captured.restored))
            case .capture(let process, let source, let longestSide, .recording(let keyFrameLimit, let duration, let movie)):
                let session = try await sessions.resolve(process, matching: matching)
                try LoginSession.require("recording")
                let recorded = await session.record(source, keyFrames: keyFrameLimit, longestSide: longestSide, movie: movie) {
                    (_: @escaping @Sendable (Int) -> Void) async throws(ApplicationFailure) in
                    do { try await Task.sleep(for: duration) } catch { throw ApplicationFailure(subject: "recording", reason: .cancelled) }
                }
                try recorded.value.get()
                return try .value(CaptureResult(frames: recorded.frames.get().map { frame in EncodedResult(Result<KeyFrame, Never>.success(frame)) }, restored: recorded.restored))
            case .scale(let image, let longestSide):
                let scaled = try image.scale(longestSide: longestSide)
                return try .value(Scaled(png: scaled.png(), width: scaled.width, height: scaled.height))
            case .diagnostics(let application, let folders, let since, let limit, let find):
                return try await .value(
                    sessions.diagnostics(
                        application: application.map { application in (application.url, application.instance) },
                        folders: folders,
                        since: since,
                        limit: Int(clamping: limit),
                        find: find,
                        matching: matching,
                    )
                )
        }
    }
}
