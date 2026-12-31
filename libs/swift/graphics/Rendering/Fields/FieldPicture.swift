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

        public static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.content, .content): true
            case (.texture(let a), .texture(let b)): a === b
            case (.file(let a), .file(let b)): a == b
            case (.image(let a), .image(let b)): a === b
            case (.made(let a), .made(let b)): type(of: a) == type(of: b) && AnyHashable(a) == AnyHashable(b)
            default: false
            }
        }

        public func hash(into hasher: inout Hasher) {
            switch self {
            case .content: hasher.combine(0)
            case .texture(let texture):
                hasher.combine(1)
                hasher.combine(ObjectIdentifier(texture))
            case .file(let url):
                hasher.combine(2)
                hasher.combine(url)
            case .image(let image):
                hasher.combine(3)
                hasher.combine(ObjectIdentifier(image))
            case .made(let source):
                hasher.combine(4)
                hasher.combine(ObjectIdentifier(type(of: source)))
                source.hash(into: &hasher)
            }
        }
    }

    public var source: Source
    public var holds: field_picture_content
    public var page = 0
    public var region: CGRect? = nil

    public init(_ source: Source, holds: field_picture_content, page: Int = 0) { (self.source, self.holds, self.page) = (source, holds, page) }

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

extension PictureSource { public var isMoving: Bool { false } }

extension FieldPicture: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self = try DesignParts.of(decoder.userInfo).picture(JSONValue(from: decoder)) }

    public func encode(to encoder: any Encoder) throws(any Error) { try DesignParts.of(encoder.userInfo).stated(self).encode(to: encoder) }
}

extension FieldPicture {
    public static let content = Self(.content, holds: .color)

    public static func texture(_ texture: any MTLTexture, holds: field_picture_content = .data) -> Self { Self(.texture(texture), holds: holds) }

    public static func file(_ url: URL, holds: field_picture_content = .color, page: Int = 0) -> Self { Self(.file(url), holds: holds, page: page) }

    public static func image(_ image: CGImage, holds: field_picture_content = .color) -> Self { Self(.image(image), holds: holds) }

    public static func made(_ source: some PictureSource, holds: field_picture_content = .color) -> Self { Self(.made(source), holds: holds) }

    public func holding(_ content: field_picture_content) -> Self {
        var picture = self
        picture.holds = content
        return picture
    }
}
