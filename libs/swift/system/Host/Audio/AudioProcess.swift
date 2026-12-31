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
    init(_ objectID: AudioObjectID) throws(any Error) {
        let process = AudioHardwareProcess(id: objectID)
        try self.init(id: process.pid, bundleIdentifier: process.bundleID.flatMap { name in name.isEmpty ? nil : name }, isRecording: process.isRunningInput, isPlaying: process.isRunningOutput)
    }

    public static var all: [Self] { get throws(HostError) { try AudioSystem.shared.processes() } }

    public static func changes() -> some AsyncSequence<Result<[Self], HostError>, Never> & Sendable {
        AudioSystem.shared.observations(of: .processes, reading: .process) { system throws(HostError) in try system.processes() }
    }
}
