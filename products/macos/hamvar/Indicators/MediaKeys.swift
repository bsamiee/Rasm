private import Algorithms
private import AppKit
private import AsyncAlgorithms
private import Concurrency
internal import CoreGraphics
internal import Desktop
private import Foundation
internal import Host
private import Interface
private import Keyboard
private import Observation
private import Synchronization
private import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated final class MediaKeys: Sendable {
    private enum Command: Sendable {
        case output(AudioOutput.Request)
        case brightness(Float?)
        case lock(Bool)
        case failure(HostError)
    }

    private struct Controls: Sendable {
        var replaces = false
        var output: AudioOutput?
        var supportsBrightness = false
        var capsLock = CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
        var pressed: [MediaKey: Command] = [:]

        func request(_ event: MediaKey.Event) -> Command? {
            let direction: Float = event.key == .brightnessDown || event.key == .volumeDown ? -1 : 1
            let step = direction / (event.modifiers.isSuperset(of: [.shift, .option]) ? 64 : 16)
            return switch event.key {
            case _ where !event.modifiers.isDisjoint(with: [.control, .command]) || event.modifiers.contains(.option) && !event.modifiers.contains(.shift): nil
            case .brightnessUp, .brightnessDown: supportsBrightness ? .brightness(replaces ? step : nil) : nil
            case .volumeUp, .volumeDown: replaces && output?.volume != nil ? .output(.step(step)) : nil
            case .mute: replaces && output?.isMuted != nil ? .output(.toggleMute) : nil
            default: nil
            }
        }

        mutating func intercept(_ key: MediaKey.Event) -> (consume: Bool, command: Command?) {
            let command: Command?
            switch key.phase {
            case .pressed:
                command = request(key)
                pressed[key.key] = command
            case .repeated: command = pressed[key.key]
            case .released: command = pressed.removeValue(forKey: key.key)
            }
            return switch (command, key.phase) {
            case (nil, _), (.brightness(nil)?, .pressed): (false, nil)
            case (.brightness(nil)?, _): (false, command)
            case (_, .released), (.output(.toggleMute)?, .repeated): (true, nil)
            default: (true, command)
            }
        }
    }

    private let controls = Mutex(Controls())
    private let audio = AsyncStream<AudioOutput.Request>.makeStream()
    private let input = AsyncStream<Command>.makeStream()

    func intercept(_ event: CGEvent) -> Bool {
        switch event.type {
        case .flagsChanged:
            let lock = event.flags.contains(.maskAlphaShift)
            switch controls.withLock({ exchange(&$0.capsLock, with: lock) }) {
            case lock: break
            default: input.continuation.yield(.lock(lock))
            }
            return false
        case _ where event.type == MediaKey.eventType:
            let key = NSEvent(cgEvent: event).flatMap(MediaKey.Event.init)
            let result = key.map { key in controls.withLock { $0.intercept(key) } }
            switch result?.command {
            case .output(let request)?: audio.continuation.yield(request)
            case let command?: input.continuation.yield(command)
            case nil: break
            }
            return result?.consume == true
        default: return false
        }
    }

    @MainActor static var backlight: (id: Display.ID, level: Float)? {
        let screens = NSScreen.screens
        let preferred = screens.screen(at: NSEvent.mouseLocation) ?? NSScreen.main
        return ([preferred].compactMap(\.self) + screens.filter { $0 !== preferred }).firstNonNil { screen in screen.displayID.flatMap { id in Backlight.display(id).level.map { (id, $0) } } }
    }

    @MainActor func run(in session: Session) async {
        defer {
            controls.withLock { $0 = Controls() }
            audio.continuation.finish()
            input.continuation.finish()
        }
        await withDiscardingTaskGroup { group in
            group.addTask { @MainActor in
                let changes = Observations { session.store.preferences.indicators.replacesVolume }
                await changes.forEach { enabled in self.controls.withLock { $0.replaces = enabled } }
            }
            group.addTask { @MainActor in
                let updates = NotificationCenter.default.signals(of: NSApplication.self, for: .didChangeScreenParameters)
                await chain([()].async, updates).forEach { _ in
                    let available = Self.backlight != nil
                    self.controls.withLock { $0.supportsBrightness = available }
                }
            }
            group.addTask { await AudioOutput.apply(self.audio.stream) { self.input.continuation.yield(.failure($0)) } }
            group.addTask { @MainActor in
                await AudioOutput.changes().forEach { reading in
                    let output = try? reading.get()
                    let previous = self.controls.withLock { exchange(&$0.output, with: output) }
                    switch (previous, reading) {
                    case (_, .failure(let error)) where !Task.isCancelled: session.report(error)
                    case (let prior?, .success(let next?)) where prior.uid == next.uid && prior.audibleLevel != next.audibleLevel:
                        switch next.audibleLevel {
                        case let level?: session.indicators.volume(level)
                        case nil: break
                        }
                    default: break
                    }
                }
            }
            await input.stream.prefix { _ in !Task.isCancelled }.forEach { command in
                switch command {
                case .failure(let error): session.report(error)
                case .lock(let enabled): session.indicators.present(.lock(enabled))
                case .brightness(let step):
                    switch Self.backlight {
                    case (let id, let level)?:
                        do {
                            let display = Backlight.display(id)
                            switch step {
                            case let step?: try display.setLevel((level + step)[within: 0...1])
                            case nil: break
                            }
                            switch display.level {
                            case let measured?: session.indicators.brightness(Double(measured), on: id)
                            case nil: break
                            }
                        } catch { session.report(error) }
                    case nil: break
                    }
                case .output: break
                }
            }
            group.cancelAll()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AudioOutput { nonisolated var audibleLevel: Double? { isMuted == true ? 0 : volume.map { Double($0) } } }
