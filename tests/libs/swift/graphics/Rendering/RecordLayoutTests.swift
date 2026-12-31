internal import CustomDump
internal import Metal
internal import ShadingLayout
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Glow: BitwiseCopyable {
    static let shader = RecordLayout(
        members: [.init(name: "count", offset: 0, layout: .init(.uint)), .init(name: "gain", offset: 4, layout: .init(.float)), .init(name: "tint", offset: 16, layout: .init(.float4))], stride: 32)

    var count: UInt32 = 0
    var gain: Float = 0
    var tint: SIMD4<Float> = .zero

    static var storage: RecordStorage<Self> { get throws(RenderingError) { try .init(fields: [.init("count", \.count), .init("gain", \.gain), .init("tint", \.tint)]) } }

    var brightness: Float { gain * tint.max() }
}

private struct Swapped: BitwiseCopyable {
    var gain: Float = 0
    var count: UInt32 = 0
    var tint: SIMD4<Float> = .zero

    static var storage: RecordStorage<Self> { get throws(RenderingError) { try .init(fields: [.init("gain", \.gain), .init("count", \.count), .init("tint", \.tint)]) } }
}

private struct Grown: BitwiseCopyable {
    var glow = Glow()
    var seed: UInt32 = 0

    static var storage: RecordStorage<Self> { get throws(RenderingError) { try .init(fields: [.init("glow", \.glow, storage: Glow.storage), .init("seed", \.seed)]) } }
}

private struct Pair: BitwiseCopyable {
    var prefix: UInt32 = 0
    var glows: [2 of Glow] = .init(repeating: Glow())

    static var storage: RecordStorage<Self> { get throws(RenderingError) { try .init(fields: [.init("prefix", \.prefix), .init("glows", \.glows, storage: .init(repeating: Glow.storage))]) } }
}

private struct Ramp: BitwiseCopyable {
    var stops: [20 of SIMD4<Float>] = .init(repeating: .zero)
    var count: UInt32 = 0

    static var storage: RecordStorage<Self> { get throws(RenderingError) { try .init(fields: [.init("stops", \.stops), .init("count", \.count)]) } }
}

private struct Table: BitwiseCopyable {
    var address: UInt64 = 0
    var count: UInt32 = 0

    static var storage: RecordStorage<Self> { get throws(RenderingError) { try .init(fields: [.init("address", \.address), .init("count", \.count)]) } }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct RecordLayoutTests {

    // --- [OFFSETS]

    @Test func readsTheOffsetsTheCompilerGaveEachField() throws {
        let lens = try #require(MemoryLayout<shading_camera_pose>.offset(of: \.lens))
        let places: [(name: String, field: PartialKeyPath<shading_camera_lens>)] = [("kind", \.kind), ("height", \.height), ("sweep", \.sweep), ("distortion.fold", \.distortion.fold)]
        let expected = places.map { _, field in MemoryLayout<shading_camera_lens>.offset(of: field).map { offset in lens + offset } }
        let fields = RecordLayout(of: shading_camera_pose.self).fields
        expectNoDifference(places.map { name, _ in fields.first { $0.name == "lens.\(name)" }?.offset }, expected)
    }

    @Test func readsAFieldBehindAnArrayOfMoreThan256Bytes() throws {
        let shader = RecordLayout(members: [.init(name: "stops", offset: 0, layout: .init(repeating: .init(.float4), count: 20)), .init(name: "count", offset: 320, layout: .init(.uint))], stride: 336)
        #expect(try shader.refusal(of: Ramp.storage.layout, named: "ramp") == nil)
    }

    @Test func aRepeatedRecordLiesOneStrideFurtherWhereverItsArrayStarts() throws {
        let layouts = try [RecordStorage<[2 of Glow]>(repeating: Glow.storage).layout, Pair.storage.layout]
        let tints = zip(layouts, ["[1].tint", "glows[1].tint"]).map { layout, name in layout.fields.first { field in field.name == name }?.offset }
        #expect(tints == [48, 64])
        #expect(RecordLayout(repeating: Glow.shader, count: 2).refusal(of: layouts[0], named: "glows") == nil)
    }

    // --- [SHADERS]

    @Test func refusesARecordInAnotherLayoutThanItsShader() throws {
        let layouts: [(host: RecordLayout, refusal: RenderingError.Requirement?)] = try [
            (Glow.storage.layout, nil), (Grown.storage.layout, .recordSize(binding: "glow", host: 48, shader: 32)), (Table.storage.layout, .recordSize(binding: "glow", host: 16, shader: 32)),
            (Swapped.storage.layout, .recordField(binding: "glow", host: "gain", shader: "count", offset: 0))
        ]
        layouts.forEach { host, refusal in #expect(Glow.shader.refusal(of: host, named: "glow") == refusal) }
    }

    @Test func refusesValuesOfAnotherKindOrSpacing() {
        let packed = RecordLayout(.float3)
        let accepted = [
            (RecordLayout(of: Float.self), RecordLayout(.float4)), (RecordLayout(of: SIMD4<Float>.self), RecordLayout(.float)), (RecordLayout(of: SIMD4<Float>.self), RecordLayout(.float4x4)),
            (RecordLayout(of: SIMD3<Float>.self), RecordLayout(.float3x3)), (RecordLayout(of: SIMD4<Float16>.self), RecordLayout(.half4)), (RecordLayout(of: Float.self), packed),
            (RecordLayout(of: Int32.self), RecordLayout(.uint)), (RecordLayout(of: SIMD4<Float>.self), RecordLayout(members: [.init(name: "tint", offset: 0, layout: .init(.float4))], stride: 16)),
            (RecordLayout(of: SIMD3<Float>.self), RecordLayout(members: [.init(name: "normal", offset: 0, layout: packed)], stride: 16))
        ]
        let refused = [
            (RecordLayout(of: Float.self), RecordLayout(.uint)), (RecordLayout(of: UInt32.self), RecordLayout(.float)), (RecordLayout(of: SIMD3<Float>.self), packed),
            (RecordLayout(of: SIMD4<Float>.self), RecordLayout(.half4)), (RecordLayout(of: SIMD4<Float>.self), Glow.shader), (RecordLayout(of: UInt64.self), RecordLayout(.uint2))
        ]
        accepted.forEach { host, shader in #expect(shader.refusal(of: host, named: "values") == nil, "\(host) as \(shader)") }
        refused.forEach { host, shader in #expect(shader.refusal(of: host, named: "values") != nil, "\(host) as \(shader)") }
    }

    @Test func takesOneValueLongerThanItsSlotAndRefusesTwo() {
        let packed = RecordLayout(.uint3)
        let host = RecordLayout(of: SIMD3<UInt32>.self)
        #expect(packed.refusal(of: host, count: 1, named: "origin") == nil)
        #expect(packed.refusal(of: host, count: 2, named: "origins") == .recordField(binding: "origins", host: nil, shader: "", offset: 12))
    }

    @Test func findsTheAddressAnyElementHoldsInTheFieldOfAHandle() throws {
        let shader = RecordLayout(members: [.init(name: "rows", offset: 0, layout: .init(.pointer)), .init(name: "count", offset: 8, layout: .init(.uint))], stride: 16)
        #expect(try shader.refusal(of: Table.storage.layout, named: "table") == nil)
        let tables = [[Table(count: 1), Table(count: 2)], [Table(count: 1), Table(address: 1 << 40, count: 2)]]
        let held = try tables.map { rows in try shader.references(in: Table.storage.layout.bytes(copying: rows.span)) }
        #expect(held == [[], [.allocation]])
        #expect(shader.references(in: nil) == [.allocation])
    }

    // --- [BYTES]

    @Test func copiesEveryStatedByteAndZeroesTheOnesBetweenThem() throws {
        var rows = [Grown](repeating: Grown(), count: 2)
        rows.withUnsafeMutableBytes { bytes in _ = unsafe bytes.initializeMemory(as: UInt8.self, repeating: 0xFF) }
        rows.indices.forEach { row in
            (rows[row].glow.count, rows[row].glow.gain, rows[row].seed) = (UInt32(row), 1, UInt32(row) + 7)
            rows[row].glow.tint = SIMD4(1, 2, 3, 4)
        }
        let bytes = try Grown.storage.layout.bytes(copying: rows.span)
        let words = stride(from: 0, to: bytes.count, by: 4).map { offset in bytes[offset..<(offset + 4)].reversed().reduce(UInt32.zero) { word, byte in word << 8 | UInt32(byte) } }
        let numbers = (1...4).map { number in Float(number).bitPattern }
        expectNoDifference(words, [0, numbers[0], 0, 0] + numbers + [7, 0, 0, 0] + [1, numbers[0], 0, 0] + numbers + [8, 0, 0, 0])
    }

    // --- [DECLARATIONS]

    @Test func aTypeWithoutStorageIsRefusedWhereverItLies() {
        let nested = #expect(throws: RenderingError.self) { try RecordStorage<Grown>(fields: [.init("glow", \.glow), .init("seed", \.seed)]) }
        #expect(nested?.refusal?.reason == .unknown)
        #expect(nested?.refusal?.place == "glow.Glow")
        #expect(RecordLayout(of: [2 of Glow].self).refusal?.reason == .unknown)
    }

    @Test func membersThatHoldNoBytesOfTheirOwnAreRefused() {
        let declared: [([RecordStorage<Glow>.Member], RenderingError.Refusal.Reason)] = [
            ([.init("brightness", \.brightness)], .absent), ([.init("count", \.count), .init("count", \.gain)], .repeated), ([.init("count", \.count), .init("first", \.count)], .unfit)
        ]
        declared.forEach { fields, reason in
            let refused = #expect(throws: RenderingError.self) { try RecordStorage(fields: fields) }
            #expect(refused?.refusal?.reason == reason)
        }
    }

    @Test func aGeneratedListingStatesTheLayoutItsTypeHas() throws {
        let listed = unsafe RecordStorage<Glow>(
            generated: #"""
                {"root": "glow", "parameters": [], "records": {"glow": {"size": 32, "stride": 32, "alignment": 16, "fields": [
                {"name": "count", "type": "uint32_t", "offset": 0, "size": 4, "alignment": 4, "scalar": "uint32"},
                {"name": "gain", "type": "float", "offset": 4, "size": 4, "alignment": 4, "scalar": "float32"},
                {"name": "tint", "type": "simd_float4", "offset": 16, "size": 16, "alignment": 16, "scalar": "float32", "lanes": 4}]}}}
                """#)
        #expect(try listed.layout == Glow.storage.layout)
    }

    @Test(
        arguments: [
            ("{", .malformed, nil), (#"{"root": "glow", "parameters": [], "records": {}}"#, .absent, "glow"),
            (#"{"root": "glow", "parameters": [], "records": {"glow": {"size": 16, "stride": 16, "alignment": 16, "fields": []}}}"#, .unfit, "Glow"),
            (
                #"""
                {"root": "glow", "parameters": [], "records": {"glow": {"size": 32, "stride": 32, "alignment": 16, "fields": [
                {"name": "glow", "type": "glow", "offset": 0, "size": 32, "alignment": 16}]}}}
                """#, .circular, "glow"
            ),
            (
                #"""
                {"root": "glow", "parameters": [], "records": {"glow": {"size": 32, "stride": 32, "alignment": 16, "fields": [
                {"name": "tint", "type": "simd_float4", "offset": 16, "size": 8, "alignment": 16, "scalar": "float32", "lanes": 4}]}}}
                """#, .unfit, "tint"
            ),
            (
                #"""
                {"root": "glow", "parameters": [], "records": {"glow": {"size": 32, "stride": 32, "alignment": 16, "fields": [
                {"name": "count", "type": "uint32_t", "offset": 0, "size": 4, "alignment": 4, "scalar": "uint32"},
                {"name": "gain", "type": "float", "offset": 2, "size": 4, "alignment": 4, "scalar": "float32"}]}}}
                """#, .unfit, nil
            )
        ] as [(StaticString, RenderingError.Refusal.Reason, String?)]) func aListingThatContradictsItselfNamesTheMemberAndExposesNone(
            listing: StaticString, reason: RenderingError.Refusal.Reason, place: String?
        )
    {
        let layout = unsafe RecordStorage<Glow>(generated: listing).layout
        #expect(layout.refusal?.reason == reason)
        #expect(layout.refusal?.place == place)
        #expect(layout.occupied.isEmpty)
    }
}
