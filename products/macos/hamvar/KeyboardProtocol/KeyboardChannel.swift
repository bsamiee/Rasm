public import Foundation
public import InputMapping

// --- [TYPES] ---------------------------------------------------------------------------

public enum KeyboardRequest: Codable, Sendable {
    case configure(KeyboardPlan, context: InputContext, at: Duration, recording: UUID?)
    case activate(UInt64)
    case context(InputContext, at: Duration)
    case progress(through: Duration, cancellation: Duration?)
    case resolve(InputSource, edge: InputEdge, route: InputRouteDecision)
    case hold([InputTrigger], press: UUID)
    case light(Bool)
    case record(UUID?)
    case pause
    case disable
}

public enum KeyboardReply: Codable, Sendable {
    public enum DeviceState: String, Codable, Sendable {
        case opened
        case detached
        case unavailable
    }

    public enum Failure: String, Codable, Sendable {
        case preferences
        case discovery
        case delivery
    }

    case ready
    case revoked
    case disabled
    case virtualDevice(UInt64, services: Set<UInt64>, keys: Set<InputTrigger>)
    case retired
    case device(UUID, DeviceState)
    case variable(String, Int, at: Duration)
    case progress(through: Duration)
    case interrupt(at: Duration)
    case performed(InputDecision<KeyboardOutput>, sent: Duration)
    case route(NormalizedInput)
    case recorded(UUID, NormalizedInput)
    case failed(Failure)
}

@objc private protocol KeyboardMessages: NSObjectProtocol, Sendable { func deliver(_ message: Data) }

private final class Receiver: NSObject, KeyboardMessages {
    let receive: @Sendable (Data) -> Void

    init(_ receive: @escaping @Sendable (Data) -> Void) { self.receive = receive }

    func deliver(_ message: Data) { receive(message) }
}

public final class KeyboardChannel<Message: Encodable & Sendable>: Sendable {
    public enum Failure: Error {
        case disconnected
        case encoding(any Error)
    }

    private let peer: (any KeyboardMessages)?

    public init<Incoming: Decodable & Sendable>(_ connection: NSXPCConnection, receive: @escaping @Sendable (Incoming) -> Void, ended: @escaping @Sendable ((any Error)?) -> Void) {
        let face = NSXPCInterface(with: (any KeyboardMessages).self)
        connection.remoteObjectInterface = face
        connection.exportedInterface = face
        connection.exportedObject = Receiver { data in do { receive(try PropertyListDecoder().decode(Incoming.self, from: data)) } catch { ended(error) } }
        connection.invalidationHandler = { ended(nil) }
        connection.interruptionHandler = { ended(Failure.disconnected) }
        peer = connection.remoteObjectProxyWithErrorHandler { ended($0) } as? any KeyboardMessages
    }

    public func send(_ message: Message) throws(Failure) {
        switch peer {
        case let peer?: do { peer.deliver(try PropertyListEncoder().encode(message)) } catch { throw .encoding(error) }
        case nil: throw .disconnected
        }
    }
}
