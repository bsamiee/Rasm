public import CoreAudio
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct AudioProcess: Hashable, Identifiable, Sendable {
    public let id: pid_t
    public internal(set) var objectID: UInt32 = kAudioObjectUnknown
    public let bundleIdentifier: String?
    public internal(set) var isRunning: Bool?
    public let isRecording: Bool
    public let isPlaying: Bool
    var generation: UInt64 = 0
}

extension AudioProcess {
    init(_ objectID: AudioObjectID) throws(any Error) {
        let process = AudioHardwareProcess(id: objectID)
        try self.init(
            id: process.pid, objectID: objectID, bundleIdentifier: process.bundleID.flatMap { name in name.isEmpty ? nil : name },
            isRunning: process.hasProperty(address: PropertyAddress(kAudioProcessPropertyIsRunning)) ? process.isRunning : nil, isRecording: process.isRunningInput, isPlaying: process.isRunningOutput)
    }

    public static var all: [Self] { get throws(HostError) { try AudioSystem.shared.processes() } }

    public static func changes() -> some AsyncSequence<Result<[Self], HostError>, Never> & Sendable {
        AudioSystem.shared.observations(of: .processes, reading: .process) { system throws(HostError) in try system.processes() }
    }

    public func deviceIDs(in direction: AudioHardwareDirection) throws(HostError) -> [UInt32]? {
        let query = HostQuery.audioProcesses
        try HostError.require(direction == .input || direction == .output, .unsupported(query))
        let system = AudioSystem.shared
        try HostError.require(generation == system.listeners.generation, .superseded(query))
        let process = try query.require(query.readAudio { try AudioHardwareSystem.shared.process(for: id) })
        try HostError.require(process.id == objectID, .superseded(query))
        let address = AudioHardware.Address(kAudioProcessPropertyDevices, of: objectID, direction)
        let devices = try process.hasProperty(address: address.property) ? system.objects(at: address) : nil
        try HostError.require(query.readAudio { try process.pid } == id, .superseded(query))
        try HostError.require(generation == system.listeners.generation, .superseded(query))
        return devices
    }
}
