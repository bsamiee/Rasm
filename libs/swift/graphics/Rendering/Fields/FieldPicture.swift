public import CoreGraphics
internal import Encoding
public import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol PictureSource: Hashable, Sendable { var isMoving: Bool { get } }

extension PictureSource { public var isMoving: Bool { false } }

@MemberwiseInit(.public) public struct FieldPicture: Hashable, Sendable {
    @MemberwiseInit(.package) package struct Samples: Equatable, Sendable {
        package let texels: [SIMD4<Float>]
        package let width: Int

        package var height: Int { width > 0 ? texels.count / width : 0 }
        package var byteCount: Int { texels.span.bytes.byteCount }
    }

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
            case .content: hasher.combine(ObjectIdentifier(Self.self))
            case .texture(let texture): hasher.combine(ObjectIdentifier(texture))
            case .file(let url): hasher.combine(url)
            case .image(let image): hasher.combine(ObjectIdentifier(image))
            case .made(let source):
                hasher.combine(ObjectIdentifier(type(of: source)))
                source.hash(into: &hasher)
            }
        }
    }

    @Init(label: "_") public var source: Source
    public var holds: field_picture_content
    public var page: Int = 0
    public var region: CGRect? = nil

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

extension FieldPicture: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self = try DesignParts.of(decoder.userInfo).picture(JSONValue(from: decoder), at: DesignParts.path(for: decoder.codingPath)) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let path = DesignParts.path(for: encoder.codingPath)
        let value = try RenderingError.catching(DesignParts.of(encoder.userInfo).stated(self), as: { (error: RenderingError) in error.under(path) })
        try value.encode(to: encoder)
    }
}

extension FieldPicture {
    public static let content = Self(.content, holds: .color)

    public static func texture(_ texture: any MTLTexture, holds: field_picture_content = .data) -> Self { Self(.texture(texture), holds: holds) }
    public static func file(_ url: URL, holds: field_picture_content = .color, page: Int = 0) -> Self { Self(.file(url), holds: holds, page: page) }
    public static func image(_ image: CGImage, holds: field_picture_content = .color) -> Self { Self(.image(image), holds: holds) }
    public static func made(_ source: some PictureSource, holds: field_picture_content = .color) -> Self { Self(.made(source), holds: holds) }

    public func holding(_ content: field_picture_content) -> Self { Self(source, holds: content, page: page, region: region) }
}
