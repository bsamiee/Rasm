internal import AsyncAlgorithms
internal import CasePathsCore
internal import CoreAudio
public import Darwin

// --- [TYPES] ---------------------------------------------------------------------------

public struct AudioProcess: Hashable, Identifiable, Sendable {
    public let id: pid_t
    public let bundleIdentifier: String?
    public let isRecording: Bool
    public let isPlaying: Bool
}

extension AudioProcess {
    private static func processes() throws(HostError) -> [AudioHardwareProcess] { try HostQuery.audioProcesses.readAudio { try AudioHardwareSystem.shared.processes } }

    public static var all: [Self] {
        get throws(HostError) {
            try processes().compactMap { process in
                Result {
                    try Self(id: process.pid, bundleIdentifier: process.bundleID.flatMap { name in name.isEmpty ? nil : name }, isRecording: process.isRunningInput, isPlaying: process.isRunningOutput)
                }[case: \.success]
            }.sorted { left, right in left.id < right.id }
        }
    }

    public static func changes() -> some AsyncSequence<Result<[Self], HostError>, Never> & Sendable {
        let changes = AudioHardwareSystem.changes(of: PropertyAddress(kAudioHardwarePropertyProcessObjectList)) {
            let running = [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput].map { selector in PropertyAddress(selector) }
            let processes = Result { () throws(HostError) in try processes() }[case: \.success] ?? []
            return Dictionary(processes.map { process in (process.id, running) }) { first, _ in first }
        }
        return chain([()].async, changes).map { _ in Result { () throws(HostError) in try all } }.removeDuplicates()
    }
}
