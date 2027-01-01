internal import Containers
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import OrderedCollections
internal import ParametersLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

private enum LampKey: String, CodingKey {
    case record, picture, profile, emitter, masks
    case maskCount = "mask_count"
}

@MemberwiseInit(.public) public struct SceneLamp: Codable, Equatable, Sendable {
    @Init(label: "_") public var record: shading_light
    public var picture: FieldPicture? = nil
    public var profile: FieldPicture? = nil
    public var emitter: shading_lamp? = nil
    public var masks: [LightMask] = []

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: LampKey.self)
        self.init(
            try fields.decode(forKey: .record), picture: try fields.decodeIfPresent(FieldPicture.self, forKey: .picture), profile: try fields.decodeIfPresent(FieldPicture.self, forKey: .profile),
            emitter: try fields.decodeIfPresent(shading_lamp.self, forKey: .emitter), masks: try fields.decodeIfPresent([LightMask].self, forKey: .masks) ?? [])
        try requirePortable(at: DesignParts.path(for: decoder.codingPath))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        try requirePortable(at: DesignParts.path(for: encoder.codingPath))
        var fields = encoder.container(keyedBy: LampKey.self)
        try fields.encode(record, forKey: .record)
        try fields.encodeIfPresent(picture, forKey: .picture)
        try fields.encodeIfPresent(profile, forKey: .profile)
        try fields.encodeIfPresent(emitter, forKey: .emitter)
        try fields.encode(masks, forKey: .masks)
    }

    public func binding(
        on device: any MTLDevice, opening open: (FieldPicture, any MTLDevice) throws(RenderingError) -> any MTLTexture = { picture, device throws(RenderingError) in try picture.texture(on: device) }
    ) throws(RenderingError) -> (record: shading_light, reaching: [any MTLResource]) {
        try requirePortable(at: "")
        var textures: OrderedDictionary<FieldPicture, any MTLTexture> = [:]
        func handle(_ picture: FieldPicture?, at key: LampKey, mask: Int? = nil) throws(RenderingError) -> UInt64 {
            try picture.map { picture throws(RenderingError) in
                try textures[picture].value { () throws(RenderingError) in
                    let place = mask.map { index in "\(LampKey.masks.stringValue)[\(index)].\(key.stringValue)" } ?? key.stringValue
                    let texture = try RenderingError.catching(open(picture, device), as: { (error: RenderingError) in SubmissionWaits.current?.blocks(error) == true ? error : error.under(place) })
                    try texture.requireSampling(on: device, at: place)
                    textures[picture] = texture
                    return texture
                }.gpuResourceID.handle
            } ?? 0
        }
        var light = record
        light.picture.handle = try handle(picture, at: .picture)
        light.profile.handle = try handle(profile?.holding(.data), at: .profile)
        let buffer =
            try masks.isEmpty
            ? nil
            : device.buffer(writing: masks.count, as: shading_light_mask.self) { rows throws(RenderingError) in
                try masks.enumerated().forEach { index, mask throws(RenderingError) in
                    var row = mask.record
                    row.picture.handle = try handle(mask.picture, at: .picture, mask: index)
                    rows.append(row)
                }
            }
        (light.masks, light.mask_count) = (buffer?.gpuAddress ?? 0, UInt32(masks.count))
        let reaching: [any MTLResource] = textures.values.elements
        return (light, reaching + [buffer].compactMap(\.self))
    }

    package func requirePortable(at place: String) throws(RenderingError) {
        let held: [(LampKey, UInt64)] = [
            (.picture, record.picture.handle), (.profile, record.profile.handle), (.emitter, UInt64(record.emitter)), (.masks, record.masks), (.maskCount, UInt64(record.mask_count))
        ]
        try held.requireUnowned(at: place)
        let cards = DesignStep.inner(LampKey.masks.stringValue, of: place)
        try RenderingError.require(masks.count <= Int(shading_light_most_masks), .invalid, at: cards, stating: "A lamp takes up to \(shading_light_most_masks) masks")
        try masks.enumerated().forEach { index, mask throws(RenderingError) in try mask.requirePortable(at: "\(cards)[\(index)]") }
    }

    package func moved(by shift: SIMD3<Double>) -> Self {
        func placed(_ center: packed_float3) -> packed_float3 { packed_float3(SIMD3<Float>(SIMD3<Double>(SIMD3<Float>(center)) + shift)) }
        var lamp = self
        lamp.record.center = record.shape == .distant ? record.center : placed(record.center)
        lamp.masks = masks.map { mask in LightMask(mask.record.with { $0.center = placed(mask.record.center) }, picture: mask.picture) }
        return lamp
    }
}

@MemberwiseInit(.public) public struct LightMask: Codable, Equatable, Sendable {
    @Init(label: "_") public var record: shading_light_mask
    public var picture: FieldPicture? = nil

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: LampKey.self)
        self.init(try fields.decode(forKey: .record), picture: try fields.decodeIfPresent(FieldPicture.self, forKey: .picture))
        try requirePortable(at: DesignParts.path(for: decoder.codingPath))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        try requirePortable(at: DesignParts.path(for: encoder.codingPath))
        var fields = encoder.container(keyedBy: LampKey.self)
        try fields.encode(record, forKey: .record)
        try fields.encodeIfPresent(picture, forKey: .picture)
    }

    package func requirePortable(at place: String) throws(RenderingError) { try [(LampKey.picture, record.picture.handle)].requireUnowned(at: place) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [(LampKey, UInt64)] {
    fileprivate func requireUnowned(at place: String) throws(RenderingError) {
        try first { _, value in value != 0 }.map { key, _ in
            RenderingError.refused(.init(.invalid, at: DesignStep.inner(key.stringValue, of: place), stating: "\(key.stringValue) is an address of one run. Supply what it points at with the light"))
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
