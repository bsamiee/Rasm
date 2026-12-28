public import CoreGraphics
internal import Encoding
public import Foundation
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol PictureSource: Hashable, Sendable { var isMoving: Bool { get } }

public struct FieldPicture: Hashable, Sendable {
    public enum Source: Hashable, Sendable {
        case content
        case texture(any MTLTexture)
        case file(URL)
        case image(CGImage)
        case made(any PictureSource)

        private var identity: AnyHashable? {
            switch self {
            case .content: nil
            case .texture(let texture): ObjectIdentifier(texture)
            case .file(let url): url
            case .image(let image): ObjectIdentifier(image)
            case .made(let source): AnyHashable(source)
            }
        }

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }

        public func hash(into hasher: inout Hasher) { hasher.combine(identity) }
    }

    public var source: Source
    public var holds: field_picture_content
    public var region: CGRect? = nil

    public init(_ source: Source, holds: field_picture_content) { (self.source, self.holds) = (source, holds) }

    package var isMoving: Bool {
        switch source {
        case .made(let made): made.isMoving
        case .content, .texture, .file, .image: false
        }
    }

    package var form: field_picture_form {
        switch source {
        case .texture(let texture) where texture.textureType == .type2DArray: .layers
        case .texture(let texture) where texture.textureType == .type3D: .volume
        case .content, .texture, .file, .image, .made: .single
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PictureSource { public var isMoving: Bool { false } }

extension FieldPicture: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self = try DesignParts.of(decoder.userInfo).picture(JSONValue(from: decoder)) }

    public func encode(to encoder: any Encoder) throws(any Error) { try DesignParts.of(encoder.userInfo).stated(self).encode(to: encoder) }
}

extension FieldPicture {
    public static let content = Self(.content, holds: .color)

    public static func texture(_ texture: any MTLTexture, holds: field_picture_content = .data) -> Self { Self(.texture(texture), holds: holds) }

    public static func file(_ url: URL, holds: field_picture_content = .color) -> Self { Self(.file(url), holds: holds) }

    public static func image(_ image: CGImage, holds: field_picture_content = .color) -> Self { Self(.image(image), holds: holds) }

    public static func made(_ source: some PictureSource, holds: field_picture_content = .color) -> Self { Self(.made(source), holds: holds) }

    public func holding(_ content: field_picture_content) -> Self {
        var picture = self
        picture.holds = content
        return picture
    }
}
