internal import EffectsLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextureComponent: Sendable {
    case red
    case green
    case blue
    case alpha

    var tag: TextureChannel {
        switch self {
        case .red: .red
        case .green: .green
        case .blue: .blue
        case .alpha: .alpha
        }
    }
}
