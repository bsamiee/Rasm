internal import Encoding
public import Host

// --- [TYPES] ---------------------------------------------------------------------------

public enum SystemLevel: Sendable {
    public struct Edit: Sendable {
        fileprivate let change: @Sendable (Float) async throws(WindowServerError) -> Float?
        fileprivate let end: @Sendable (_ keeping: Bool) async throws(WindowServerError) -> Void

        @discardableResult @concurrent public func apply(_ fraction: Float) async throws(WindowServerError) -> Float? { try await change(fraction) }
        @concurrent public func finish(keeping: Bool) async throws(WindowServerError) { try await end(keeping) }
    }

    case volume(AudioOutput)
    case brightness(Backlight)

    public var fraction: Float? {
        switch self {
        case .volume(let output): output.volume
        case .brightness(let light): light.level
        }
    }

    @concurrent public func beginEdit() async throws(WindowServerError) -> Edit {
        switch self {
        case .brightness(let light):
            let edit = try light.beginEdit()
            return Edit { fraction throws(WindowServerError) in
                try edit.apply(fraction)
                return light.level
            } end: { keeping throws(WindowServerError) in
                try keeping ? edit.commit() : edit.restore()
            }
        case .volume(let output):
            let edit = try await WindowServerError.catching { try await output.beginEdit() }
            return Edit { fraction throws(WindowServerError) in
                try await WindowServerError.catching { try await edit.apply(.level(fraction)).volume }
            } end: { keeping throws(WindowServerError) in
                try await WindowServerError.catching { try await keeping ? edit.commit() : edit.restore() }
            }
        }
    }

    @concurrent public func set(_ fraction: Float) async throws(WindowServerError) {
        switch self {
        case .brightness(let light): try light.setLevel(fraction)
        case .volume(let output): _ = try await WindowServerError.catching { try await output.apply(.level(fraction)) }
        }
    }
}
