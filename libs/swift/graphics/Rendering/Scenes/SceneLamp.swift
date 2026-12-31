internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SceneLamp: Codable, Equatable, Sendable {
    private enum CodingKeys: CodingKey {
        case record
        case picture
        case profile
        case emitter
        case masks
    }

    @Init(label: "_") public var record: shading_light
    public var picture: FieldPicture? = nil
    public var profile: FieldPicture? = nil
    public var emitter: shading_lamp? = nil
    public var masks: [LightMask] = []

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            try fields.decode(forKey: .record), picture: try fields.decodeIfPresent(FieldPicture.self, forKey: .picture), profile: try fields.decodeIfPresent(FieldPicture.self, forKey: .profile),
            emitter: try fields.decodeIfPresent(shading_lamp.self, forKey: .emitter), masks: try fields.decodeIfPresent([LightMask].self, forKey: .masks) ?? [])
        try requirePortable(at: DesignParts.path(for: decoder.codingPath))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        try requirePortable(at: DesignParts.path(for: encoder.codingPath))
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(record, forKey: .record)
        try fields.encodeIfPresent(picture, forKey: .picture)
        try fields.encodeIfPresent(profile, forKey: .profile)
        try fields.encodeIfPresent(emitter, forKey: .emitter)
        try fields.encode(masks, forKey: .masks)
    }

    package func requirePortable(at place: String) throws(RenderingError) {
        let held = [("picture", record.picture.handle), ("profile", record.profile.handle), ("emitter", UInt64(record.emitter)), ("masks", record.masks), ("mask_count", UInt64(record.mask_count))]
        try held.requireUnowned(at: place)
        let cards = DesignStep.inner("masks", of: place)
        try RenderingError.require(masks.count <= Int(shading_light_most_masks), .invalid, at: cards, stating: "A lamp takes up to \(shading_light_most_masks) masks")
        try masks.enumerated().encodeEach { index, mask throws(RenderingError) in try mask.requirePortable(at: "\(cards)[\(index)]") }
    }

    package func moved(by shift: SIMD3<Double>) -> Self {
        func placed(_ center: packed_float3) -> packed_float3 { packed_float3(SIMD3<Float>(SIMD3<Double>(SIMD3<Float>(center)) + shift)) }
        var lamp = self
        lamp.record.center = record.shape == .distant ? record.center : placed(record.center)
        lamp.masks = masks.map { mask in
            var moved = mask
            moved.record.center = placed(mask.record.center)
            return moved
        }
        return lamp
    }

    public func binding(
        on device: any MTLDevice, opening open: (FieldPicture, any MTLDevice) throws(RenderingError) -> any MTLTexture = { picture, device throws(RenderingError) in try picture.texture(on: device) }
    ) throws(RenderingError) -> (record: shading_light, reaching: [any MTLResource]) {
        try requirePortable(at: "")
        var reaching: [any MTLResource] = []
        func handle(_ picture: FieldPicture?, at place: String) throws(RenderingError) -> UInt64 {
            let texture = try picture.map { picture throws(RenderingError) in try Result { () throws(RenderingError) in try open(picture, device) }.mapError { error in error.under(place) }.get() }
            try texture?.requireSampling(on: device, at: place)
            reaching += texture.map { texture in [texture] } ?? []
            return texture?.gpuResourceID.handle ?? 0
        }
        var light = record
        light.picture.handle = try handle(picture, at: "picture")
        light.profile.handle = try handle(profile?.holding(.data), at: "profile")
        let rows = try masks.enumerated().map { index, mask throws(RenderingError) in
            var row = mask.record
            row.picture.handle = try handle(mask.picture, at: "masks[\(index)].picture")
            return row
        }
        let buffer = try rows.isEmpty ? nil : device.buffer(copying: rows.span)
        (light.masks, light.mask_count) = (buffer?.gpuAddress ?? 0, UInt32(rows.count))
        return (light, reaching + (buffer.map { [$0] } ?? []))
    }
}

@MemberwiseInit(.public) public struct LightMask: Codable, Equatable, Sendable {
    private enum CodingKeys: CodingKey {
        case record
        case picture
    }

    @Init(label: "_") public var record: shading_light_mask
    public var picture: FieldPicture? = nil

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(try fields.decode(forKey: .record), picture: try fields.decodeIfPresent(FieldPicture.self, forKey: .picture))
        try requirePortable(at: DesignParts.path(for: decoder.codingPath))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        try requirePortable(at: DesignParts.path(for: encoder.codingPath))
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(record, forKey: .record)
        try fields.encodeIfPresent(picture, forKey: .picture)
    }

    package func requirePortable(at place: String) throws(RenderingError) { try [("picture", record.picture.handle)].requireUnowned(at: place) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [(String, UInt64)] {
    fileprivate func requireUnowned(at place: String) throws(RenderingError) {
        try first { _, value in value != 0 }.map { name, _ in
            RenderingError.refused(.init(.invalid, at: DesignStep.inner(name, of: place), stating: "\(name) is an address of one run. Supply what it points at with the light"))
        }?.raise()
    }
}

extension MTLTexture {
    package func requireSampling(on device: any MTLDevice, at place: String) throws(RenderingError) {
        try RenderingError.require(self.device === device, .unfit, at: place, stating: "The picture belongs to a different device")
        try RenderingError.require(
            textureType == .type2D && sampleCount == 1 && allows(.shaderRead) && pixelFormat.canFilter(on: device), .unfit, at: place,
            stating: "The light needs a filterable, readable two-dimensional texture")
    }
}
