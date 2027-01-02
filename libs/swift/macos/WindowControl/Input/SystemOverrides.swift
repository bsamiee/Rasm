internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import Keyboard
internal import Processes
internal import System
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

struct SystemOverrides: Codable, Hashable, Sendable {
    var boot: UUID?
    var symbolicHotKeys: [SystemShortcut.Reservation] = []
    var keyMappings: [UserKeyMappings.Claim] = []

    fileprivate var isEmpty: Bool { symbolicHotKeys.isEmpty && keyMappings.isEmpty }

    fileprivate func rebased(onto current: Self, from persisted: Self) -> Self {
        func field<Entry: Equatable>(_ path: KeyPath<Self, [Entry]>) -> [Entry] { self[keyPath: path] == persisted[keyPath: path] ? current[keyPath: path] : self[keyPath: path] }
        return Self(boot: boot, symbolicHotKeys: field(\.symbolicHotKeys), keyMappings: field(\.keyMappings))
    }
}

@MainActor final class SystemOverrideJournal {
    private let store: (file: CodableFile<SystemOverrides>, path: FilePath, boot: UUID)?
    private let replace: (CodableFile<SystemOverrides>, SystemOverrides) throws(FileError) -> Void
    private let recovery: (executable: FilePath, arguments: [String])?
    private let logger = Logger()
    private var newest: SystemOverrides
    private var persisted: SystemOverrides
    private var exitCommand: ExitCommand?

    init(
        at path: FilePath?, boot: UUID?, recovery: (executable: FilePath, arguments: [String])?,
        replace: @escaping (CodableFile<SystemOverrides>, SystemOverrides) throws(FileError) -> Void = { file, value throws(FileError) in try file.write(value) }
    ) {
        store = boot.flatMap { boot in path.map { path in (CodableFile(path.url), path, boot) } }
        (self.recovery, self.replace) = (recovery, replace)
        (newest, persisted) = (SystemOverrides(boot: boot), SystemOverrides(boot: boot))
    }

    func pending() throws(WindowControlError) -> SystemOverrides {
        let current = try stored()
        (newest, persisted) = (newest.rebased(onto: current, from: persisted), current)
        try write(newest)
        return newest
    }

    func record<Entry: Equatable>(_ field: WritableKeyPath<SystemOverrides, [Entry]>, as entries: [Entry], isIntent: Bool = false) throws(WindowControlError) {
        var next = newest
        next[keyPath: field] = entries
        try write(next, isIntent: isIntent)
    }

    private func stored() throws(WindowControlError) -> SystemOverrides {
        try store.map { store throws(WindowControlError) in
            do throws(FileError) { return try store.file.read().flatMap { saved in saved.boot == store.boot ? saved : nil } ?? SystemOverrides(boot: store.boot) } catch {
                throw WindowControlError.statePersistenceFailed(path: store.path, cause: error).adding([arm(true)])
            }
        } ?? persisted
    }

    private func write(_ next: SystemOverrides, isIntent: Bool = false) throws(WindowControlError) {
        let saving: Result<WindowControlError?, WindowControlError> =
            next == persisted
            ? .success(nil)
            : Result { () throws(WindowControlError) in
                try store.flatMap { store throws(WindowControlError) in try WindowControlError.replacing(store.path) { () throws(FileError) in try replace(store.file, next) } }
            }
        let (refusal, unflushed) = (saving.failure, saving.success.flatMap(\.self))
        logger.log(level: unflushed == nil ? .debug : .error, "Recorded system key overrides: \(unflushed?.localizedDescription ?? "saved")")
        persisted = refusal == nil ? next : persisted
        newest = isIntent && refusal != nil ? newest : next
        try WindowControlError([refusal, arm(persisted != newest || !newest.isEmpty)])?.raise()
    }

    private func arm(_ isNeeded: Bool) -> WindowControlError? {
        do throws(Errno) {
            switch (isNeeded, exitCommand == nil) {
            case (true, true): exitCommand = try recovery.map { command throws(Errno) in try ExitCommand(command.executable, arguments: command.arguments) }
            case (false, false): try exitCommand.take()?.cancel()
            case (true, false), (false, true): return nil
            }
            return nil
        } catch { return WindowControlError(error) }
    }
}
