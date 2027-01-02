internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
public import Desktop
internal import Foundation
internal import Host
public import Keyboard
internal import Observation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class MediaKeySession: Sendable {
    public enum Change: Sendable {
        case volume(Double)
        case brightness(Display.ID, Double)
        case capsLock(Bool)
    }

    private enum Command: Sendable {
        case output(AudioOutput.Request)
        case brightness(Float?)
        case capsLock(Bool)
        case failure(HostError)

        func submit(to session: MediaKeySession) {
            switch self {
            case .output(let request): session.audio.continuation.yield(request)
            case .brightness, .capsLock, .failure: session.input.continuation.yield(self)
            }
        }
    }

    private struct Controls: Sendable {
        var replaces: Set<MediaKey> = []
        var output: AudioOutput?
        var supportsBrightness = false
        var capsLock = CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
        var pressed = [MediaKey: Command](minimumCapacity: MediaKey.allCases.count)

        func request(_ event: MediaKey.Event) -> Command? {
            let step = Float(event.step)
            let replaces = replaces.contains(event.key)
            let acts = event.modifiers.isDisjoint(with: [.control, .command]) && (!event.modifiers.contains(.option) || event.modifiers.contains(.shift))
            let commands: [MediaKey: (isSupported: Bool, command: Command)] = [
                .brightnessUp: (supportsBrightness, .brightness(replaces ? step : nil)), .brightnessDown: (supportsBrightness, .brightness(replaces ? -step : nil)),
                .volumeUp: (replaces && output?.volume != nil, .output(.step(step))), .volumeDown: (replaces && output?.volume != nil, .output(.step(-step))),
                .mute: (replaces && output?.isMuted != nil, .output(.toggleMute))
            ]
            return commands[event.key].flatMap { candidate in acts && candidate.isSupported ? candidate.command : nil }
        }

        mutating func intercept(_ key: MediaKey.Event) -> (consume: Bool, command: Command?) {
            let command = key.phase == .pressed ? request(key) : pressed[key.key]
            pressed[key.key] = key.phase == .released ? nil : command
            return switch (command, key.phase) {
            case (nil, _), (.brightness(nil)?, .pressed): (false, nil)
            case (.brightness(nil)?, _): (false, command)
            case (.some, .released), (.output(.toggleMute)?, .repeated): (true, nil)
            case (.some, .pressed), (.some, .repeated): (true, command)
            }
        }
    }

    private let controls = Mutex(Controls())
    private let audio = AsyncStream<AudioOutput.Request>.makeStream()
    private let input = AsyncStream<Command>.makeStream()

    public init() {}

    public func intercept(_ event: CGEvent) -> Bool {
        let outcome: (consume: Bool, command: Command?) =
            switch event.type {
            case .flagsChanged:
                controls.withLock { state in
                    let lock = event.flags.contains(.maskAlphaShift)
                    return (false, exchange(&state.capsLock, with: lock) == lock ? nil : .capsLock(lock))
                }
            case MediaKey.eventType: NSEvent(cgEvent: event).flatMap(MediaKey.Event.init).map { key in controls.withLock { $0.intercept(key) } } ?? (false, nil)
            default: (false, nil)
            }
        outcome.command?.submit(to: self)
        return outcome.consume
    }

    public var volume: Double? { controls.withLock { $0.output?.audibleLevel } }

    @MainActor public static var displays: [Display.ID] {
        let screens = NSScreen.screens
        let preferred = screens.screen(at: NSEvent.mouseLocation) ?? NSScreen.main
        return ([preferred].compactMap(\.self) + screens.filter { $0 !== preferred }).compactMap(\.displayID)
    }

    @MainActor public func run(
        replacing: @escaping @MainActor () -> Set<MediaKey>, displays: @escaping @MainActor () -> [Display.ID] = { MediaKeySession.displays }, onChange: @escaping @MainActor (Change) -> Void,
        onFailure: @escaping @MainActor (WindowServerError) -> Void
    ) async {
        defer {
            controls.withLock { $0 = Controls() }
            audio.continuation.finish()
            input.continuation.finish()
        }
        @MainActor func deliver(_ event: Result<Change, WindowServerError>) {
            switch event {
            case .success(let value): onChange(value)
            case .failure(let error): onFailure(error)
            }
        }
        await withDiscardingTaskGroup { group in
            group.addTask { @MainActor in
                let changes = Observations { replacing() }.removeDuplicates()
                await changes.forEach { enabled in self.controls.withLock { $0.replaces = enabled } }
            }
            group.addTask { @MainActor in
                let updates = NotificationCenter.default.signals(of: NSApplication.self, for: .didChangeScreenParameters)
                await chain([()].async, updates).forEach { _ in
                    let available = (try? await Backlight.displayLevel(preferring: displays())) != nil
                    self.controls.withLock { $0.supportsBrightness = available }
                }
            }
            group.addTask { await AudioOutput.apply(self.audio.stream) { self.input.continuation.yield(.failure($0)) } }
            group.addTask { @MainActor in
                await AudioOutput.changes().compactMap { reading -> Result<Change, WindowServerError>? in
                    let previous = self.controls.withLock { exchange(&$0.output, with: try? reading.get()) }
                    return switch (previous, reading) {
                    case (_, .failure(let error)) where !Task.isCancelled: .failure(.init(classifying: error))
                    case (let prior?, .success(let next?)) where prior.uid == next.uid && prior.audibleLevel != next.audibleLevel: next.audibleLevel.map { .success(.volume($0)) }
                    case (_, .success), (_, .failure): nil
                    }
                }.forEach(deliver)
            }
            await input.stream.prefix { _ in !Task.isCancelled }.compactMap { command -> Result<Change, WindowServerError>? in
                switch command {
                case .failure(let error): return .failure(.init(classifying: error))
                case .capsLock(let enabled): return .success(.capsLock(enabled))
                case .output: return nil
                case .brightness(let step):
                    do throws(WindowServerError) {
                        let reading = try await Backlight.displayLevel(preferring: displays(), step: step)
                        return reading.map { .success(.brightness($0.id, Double($0.level))) }
                    } catch { return .failure(error) }
                }
            }.forEach(deliver)
            group.cancelAll()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AudioOutput { fileprivate var audibleLevel: Double? { isMuted == true ? 0 : volume.map { Double($0) } } }
