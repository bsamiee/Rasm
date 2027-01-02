private import Encoding
private import Files
private import Foundation
private import HIDDevices
private import HamvarCommand
private import Host
private import Hosting
private import IdentifiedCollections
private import InputMapping
private import JSONRPC
private import Tagged

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Session {
    @concurrent nonisolated func serveMappings() async {
        let method = HamvarCommand.Command.mappings
        do {
            let state = AppIdentity.current.state
            try state.createDirectory()
            try await method.serve(on: .socket(state.appending(component: method.name))) { operation async throws(CommandError) in try await self.perform(operation) }
        } catch { await report(error) }
    }

    private func perform(_ operation: MappingCommand.Operation) async throws(CommandError) -> [String] {
        func json(_ value: some Encodable) throws(CommandError) -> [String] {
            try CommandError.catching { [String(decoding: try JSONEncoder(outputFormatting: [.sortedKeys]).encode(value), as: UTF8.self)] }
        }
        switch operation {
        case .profiles: return store.imported?.entries.map(\.name) ?? []
        case .current: return [try CommandError.require(store.imported?.current?.name, or: .unavailable)]
        case .select(let name):
            let profiles = try CommandError.require(store.imported, or: .unavailable)
            let indices = profiles.entries.indices.filter { profiles.entries[$0].name == name }
            try CommandError.require(indices.count <= 1, .ambiguous(name))
            try await store.selectMapping(CommandError.require(indices.first, or: .unknown(name)), from: profiles)
        case .devices: return try json(MappingCommand.connectedDevices(devices.all.map(\.entry), identifiers: store.imported?.global.identifiers ?? []))
        case .systemVariables: return try json(MappingCommand.json(input.context.systemVariables))
        case .multitouch: return try json(MappingCommand.json(input.context.multitouchVariables))
        case .assign(let values): values.forEach { input.assign(.init(name: $0.key, down: .set($0.value)), edge: .pulse) }
        case .publish, .remove:
            do throws(FileError) {
                try await store.save { current in
                    var next = current
                    next.keyboard.beforeLogin = operation == .publish
                    return next
                }
            } catch { throw .failed(error) }
        case .guidance: navigation.present(.setup)
        case .stream, .watch, .lint, .format, .evaluate, .render, .help, .version, .versionNumber: throw .parameters
        }
        return []
    }
}
