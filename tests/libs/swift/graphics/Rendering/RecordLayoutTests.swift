internal import CustomDump
internal import Encoding
internal import Foundation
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

    @Test(
        arguments: try [
            (Glow.storage.layout, nil), (Grown.storage.layout, .recordSize(binding: "glow", host: 48, shader: 32)), (Table.storage.layout, .recordSize(binding: "glow", host: 16, shader: 32)),
            (Swapped.storage.layout, .recordField(binding: "glow", host: "gain", shader: "count", offset: 0))
        ] as [(RecordLayout, RenderingError.Requirement?)]) func refusesARecordInAnotherLayoutThanItsShader(host: RecordLayout, refusal: RenderingError.Requirement?)
    { #expect(Glow.shader.refusal(of: host, named: "glow") == refusal) }

    @Test(arguments: [
        (RecordLayout(of: Float.self), RecordLayout(.float4)), (RecordLayout(of: SIMD4<Float>.self), RecordLayout(.float)), (RecordLayout(of: SIMD4<Float>.self), RecordLayout(.float4x4)),
        (RecordLayout(of: SIMD3<Float>.self), RecordLayout(.float3x3)), (RecordLayout(of: SIMD4<Float16>.self), RecordLayout(.half4)), (RecordLayout(of: Float.self), RecordLayout(.float3)),
        (RecordLayout(of: Int32.self), RecordLayout(.uint)), (RecordLayout(of: SIMD4<Float>.self), RecordLayout(members: [.init(name: "tint", offset: 0, layout: .init(.float4))], stride: 16)),
        (RecordLayout(of: SIMD3<Float>.self), RecordLayout(members: [.init(name: "normal", offset: 0, layout: .init(.float3))], stride: 16))
    ]) func theHostSuppliesEveryValueItsShaderReads(host: RecordLayout, shader: RecordLayout) { #expect(shader.refusal(of: host, named: "values") == nil) }

    @Test(
        arguments: [
            (RecordLayout(of: Float.self), RecordLayout(.uint), "", "", 0), (RecordLayout(of: UInt32.self), RecordLayout(.float), "", "", 0),
            (RecordLayout(of: SIMD3<Float>.self), RecordLayout(.float3), nil, "", 12), (RecordLayout(of: SIMD4<Float>.self), RecordLayout(.half4), "", "", 0),
            (RecordLayout(of: SIMD4<Float>.self), Glow.shader, "", "count", 0), (RecordLayout(of: UInt64.self), RecordLayout(.uint2), "", "", 0)
        ] as [(RecordLayout, RecordLayout, String?, String, Int)]) func refusesValuesOfAnotherKindOrSpacing(host: RecordLayout, shader: RecordLayout, held: String?, read: String, offset: Int)
    { #expect(shader.refusal(of: host, named: "values") == .recordField(binding: "values", host: held, shader: read, offset: offset)) }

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

    @Test func anEmptyListOfAlignedRecordsLeavesTheFollowingRowsAtTheStart() throws {
        let storage = try Glow.storage
        let empty: [Glow] = []
        let color = Glow(gain: 2, tint: SIMD4(1, 2, 3, 4))
        let rows = RecordRows(empty, storage: storage) + RecordRows([color], storage: storage)
        #expect(rows.refusals.isEmpty)
        try #require(rows.bytes.count == MemoryLayout<Glow>.stride)
        let tint = rows.bytes.bytes.load(fromByteOffset: 16, as: SIMD4<Float>.self)
        let bytes = storage.layout.bytes(copying: empty.span)
        #expect(tint == color.tint)
        #expect(bytes.isEmpty)
    }

    @Test(arguments: [UInt32(0x3F80_0000), 0x8000_0000, 0x7FC0_0123], [UInt8.zero, .max]) func copiesEveryStatedBitAndZeroesThePadding(gain: UInt32, padding: UInt8) throws {
        var rows = [Grown](repeating: Grown(), count: 2)
        rows.withUnsafeMutableBytes { bytes in _ = unsafe bytes.initializeMemory(as: UInt8.self, repeating: padding) }
        rows.indices.forEach { row in
            (rows[row].glow.count, rows[row].glow.gain, rows[row].seed) = (UInt32(row), Float(bitPattern: gain), UInt32(row) + 7)
            rows[row].glow.tint = SIMD4(1, 2, 3, 4)
        }
        let bytes = try Grown.storage.layout.bytes(copying: rows.span)
        let words = bytes.withUnsafeBytes { buffer in
            stride(from: 0, to: buffer.count, by: MemoryLayout<UInt32>.stride).map { offset in unsafe buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        }
        let numbers = (1...4).map { number in Float(number).bitPattern }
        expectNoDifference(words, [0, gain, 0, 0] + numbers + [7, 0, 0, 0] + [1, gain, 0, 0] + numbers + [8, 0, 0, 0])
    }

    // --- [DECLARATIONS]

    @Test(arguments: [Int128(Int64.min), 9_007_199_254_740_993, Int128(UInt64.max)], [false, true]) func aChoicePreservesAllTheBitsOfItsNativeValue(value: Int128, quoted: Bool) throws {
        let number = quoted ? "\"\(value)\"" : String(value)
        let row = #"{"name":"limit","title":"Limit","value":\#(number)}"#
        let choice = try JSONDecoder().decode(RecordParameter.Case.self, from: Data(row.utf8))
        #expect(choice.value == value)
    }

    @Test(arguments: ["0.25", #""1.0""#, #""18446744073709551615!""#, "true"]) func aChoiceRefusesANonintegerValue(_ number: String) {
        let row = #"{"name":"limit","title":"Limit","value":\#(number)}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(RecordParameter.Case.self, from: Data(row.utf8)) }
    }

    @Test(arguments: [
        (#""least":"9007199254740993","most":"9007199254740992""#, "most"), (#""usual_least":5,"usual_most":4"#, "usual_most"),
        (#""least":2,"most":7,"flags":true,"cases":[{"name":"near","title":"Near","value":1},{"name":"far","title":"Far","value":8}]"#, "most")
    ]) func anEmptyRangeIsRefusedAtItsUpperBound(limits: String, endpoint: String) {
        let row = #"{"path":"options","title":"Options","kind":"choice","scalar":"uint64",\#(limits)}"#
        let error = #expect(throws: DecodingError.self) { try JSONDecoder().decode(RecordParameter.self, from: Data(row.utf8)) }
        let path = if case .dataCorrupted(let context) = error { context.codingPath.map(\.stringValue) } else { [String]() }
        #expect(path == [endpoint])
    }

    @Test(arguments: [(0, []), (3, nil), (7, ["first", "pair", "both"])] as [(Int128, [String]?)]) func overlappingOptionsKeepEveryBitWhenNamesAloneCannot(value: Int128, names: [String]?) throws {
        let flags: [RecordParameter.Case] = [
            .init(name: "first", title: "First", meaning: nil, value: 1), .init(name: "pair", title: "Pair", meaning: nil, value: 6), .init(name: "both", title: "Both", meaning: nil, value: 5)
        ]
        let encoded = flags.stated(value, isCombined: true)
        expectNoDifference(encoded, names.map { .array($0.map(JSONValue.string)) } ?? .integer(value))
        #expect(try flags.number(encoded, isCombined: true, at: "options") { word in UInt8(exactly: word) != nil } == value)
    }

    @Test func anOptionSetUsesNamesOnlyWhenTheyRecoverEveryBit() throws {
        let mask: Int128 = 1 << 63
        let row = #"""
            {"path":"options","title":"Options","kind":"choice","scalar":"uint64","least":2,"most":"9223372036854775809","flags":true,
             "cases":[{"name":"none","title":"None","value":0},{"name":"enabled","title":"Enabled","value":1},{"name":"remote","title":"Remote","value":"9223372036854775808"}]}
            """#
        let parameter = try JSONDecoder().decode(RecordParameter.self, from: Data(row.utf8))
        let flags = parameter.cases
        expectNoDifference(parameter.mask, mask + 1)
        expectNoDifference(parameter.integerLimits, mask...(mask + 1))
        #expect(parameter.refusal(of: .integer(mask), at: "options") == nil)
        #expect(parameter.refusal(of: .integer(mask + 1), at: "options") == nil)
        #expect(parameter.refusal(of: .integer(mask + 2), at: "options")?.reason == .unknown)
        let outside = try #require(parameter.refusal(of: .integer(1), at: "options"))
        #expect(outside.reason == .outside(Double(mask)...Double(mask + 1)))
        #expect(outside.place == "options")
        #expect(outside.description.contains("9223372036854775808 to 9223372036854775809"))
        expectNoDifference(flags.names(for: 0, isCombined: true), ["none"])
        expectNoDifference(flags.names(for: mask + 1, isCombined: true), ["enabled", "remote"])
        #expect(flags.names(for: mask + 1, isCombined: false) == nil)
        #expect(flags.names(for: mask + 3, isCombined: true) == nil)
        let exact = flags + [.init(name: "connected", title: "Connected", meaning: nil, value: mask + 1)]
        expectNoDifference(exact.names(for: mask + 1, isCombined: true), ["connected"])
        let names = try flags.number(JSONValue.array([.integer(1), .string("remote")]), isCombined: true, at: "options") { word in UInt64(exactly: word) != nil }
        #expect(names == mask + 1)
        let error = try #require(throws: RenderingError.self) { try flags.number(.array([.string("remote"), .integer(2)]), isCombined: true, at: "options") { word in UInt64(exactly: word) != nil } }
        #expect(error.refusal?.place == "options[1]")
    }

    @Test func aTypeWithoutStorageIsRefusedWhereverItLies() {
        let nested = #expect(throws: RenderingError.self) { try RecordStorage<Grown>(fields: [.init("glow", \.glow), .init("seed", \.seed)]) }
        #expect(nested?.refusal?.reason == .unknown)
        #expect(nested?.refusal?.place == "glow.Glow")
        #expect(RecordLayout(of: [2 of Glow].self).refusal?.reason == .unknown)
    }

    @Test(
        arguments: [([.init("brightness", \.brightness)], .absent), ([.init("count", \.count), .init("count", \.gain)], .repeated), ([.init("count", \.count), .init("first", \.count)], .unfit)]
            as [([RecordStorage<Glow>.Member], RenderingError.Refusal.Reason)]) private func membersThatHoldNoBytesOfTheirOwnAreRefused(
            fields: [RecordStorage<Glow>.Member], reason: RenderingError.Refusal.Reason
        )
    {
        let refused = #expect(throws: RenderingError.self) { try RecordStorage(fields: fields) }
        #expect(refused?.refusal?.reason == reason)
    }

    @Test func aGeneratedListingStatesTheLayoutItsTypeHas() throws {
        let listed = unsafe RecordStorage<Glow>(
            generated: #"""
                {"root": "glow_record", "imported": "Glow", "parameters": [], "records": {"glow_record": {"size": 32, "stride": 32, "alignment": 16, "fields": [
                {"name": "count", "type": "uint32_t", "offset": 0, "size": 4, "alignment": 4, "scalar": "uint32"},
                {"name": "gain", "type": "float", "offset": 4, "size": 4, "alignment": 4, "scalar": "float32"},
                {"name": "tint", "type": "simd_float4", "offset": 16, "size": 16, "alignment": 16, "scalar": "float32", "lanes": 4}]}}}
                """#)
        #expect(try listed.layout == Glow.storage.layout)
    }

    @Test(
        arguments: [
            ("{", .malformed, nil), (#"{"root": "glow", "parameters": [], "records": {}}"#, .absent, "glow"),
            (#"{"root":"glow","imported":"Swapped","parameters":[],"records":{"glow":{"size":32,"stride":32,"alignment":16,"fields":[]}}}"#, .unfit, "Glow"),
            (
                #"""
                {"root":"glow","parameters":[],"records":{"glow":{"size":32,"stride":32,"alignment":16,"fields":[
                {"name":"count","type":"uint32_t","offset":0,"size":4,"alignment":4,"scalar":"uint32"},
                {"name":"gain","type":"float","offset":4,"size":4,"alignment":4,"scalar":"float32","when":{"path":"count","value":"4294967296"}}]}}}
                """#, .unknown, "glow.gain"
            ),
            (
                #"""
                {"root":"glow","parameters":[],"records":{"glow":{"size":32,"stride":32,"alignment":16,"fields":[
                {"name":"gain","type":"float","offset":4,"size":4,"alignment":4,"scalar":"float32","lanes":0}]}}}
                """#, .unfit, "gain"
            ),
            (
                #"""
                {"root":"glow","parameters":[],"records":{"glow":{"size":32,"stride":32,"alignment":16,"fields":[
                {"name":"tint","type":"float","offset":16,"size":16,"alignment":4,"scalar":"float32","dimensions":[2,2],"strides":[8,8]}]}}}
                """#, .unfit, "tint"
            ),
            (
                #"""
                {"root":"glow","parameters":[],"records":{"glow":{"size":32,"stride":32,"alignment":16,"fields":[
                {"name":"gain","type":"float","offset":4,"size":4,"alignment":4,"scalar":"float64"}]}}}
                """#, .unfit, "gain"
            ),
            (
                #"""
                {"root":"glow","parameters":[],"records":{"glow":{"size":32,"stride":32,"alignment":16,"fields":[
                {"name":"tint","type":"custom","offset":16,"size":16,"alignment":16}]}}}
                """#, .unknown, "tint"
            ), (#"{"root": "glow", "parameters": [], "records": {"glow": {"size": 16, "stride": 16, "alignment": 16, "fields": []}}}"#, .unfit, "Glow"),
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
