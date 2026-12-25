internal import ImagingLayout
internal import Metal
internal import Testing
internal import VectorLayout

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Glow: BitwiseCopyable {
    var count: UInt32 = 0
    var gain: Float = 0
    var tint: SIMD4<Float> = .zero

    static let shader = RecordLayout(.members([("count", 0, .init(.uint)), ("gain", 4, .init(.float)), ("tint", 16, .init(.float4))]), stride: 32)
}

private struct Swapped: BitwiseCopyable {
    var gain: Float = 0
    var count: UInt32 = 0
    var tint: SIMD4<Float> = .zero
}

private struct Grown: BitwiseCopyable {
    var glow = Glow()
    var seed: UInt32 = 0
}

private struct Ramp: BitwiseCopyable {
    var stops: [20 of SIMD4<Float>] = .init(repeating: .zero)
    var count: UInt32 = 0
}

private struct Table: BitwiseCopyable {
    var address: UInt64 = 0
    var count: UInt32 = 0
}

// --- [TESTS] ---------------------------------------------------------------------------

struct RecordLayoutTests {
    @Test func readsTheOffsetsTheCompilerGaveEachField() throws {
        let plates = RecordLayout(of: HalftonePlates.self)
        let primitive = RecordLayout(of: VectorPrimitive.self)
        let expected = [
            (plates, "crossOnset", MemoryLayout<HalftonePlates>.offset(of: \.crossOnset)), (plates, "centerOffset", MemoryLayout<HalftonePlates>.offset(of: \.centerOffset)),
            (primitive, "strokeWidth", MemoryLayout<VectorPrimitive>.offset(of: \.strokeWidth)), (primitive, "blendMode", MemoryLayout<VectorPrimitive>.offset(of: \.blendMode))
        ]
        expected.forEach { layout, name, offset in #expect(layout.fields.first { $0.name == name }?.offset == offset, "\(name)") }
        #expect(plates.stride == MemoryLayout<HalftonePlates>.stride)
    }

    @Test func readsAFieldBehindAnArrayOfMoreThan256Bytes() {
        let shader = RecordLayout(.members([("stops", 0, .array(.init(.float4), count: 20, stride: 16)), ("count", 320, .init(.uint))]), stride: 336)
        #expect(RecordLayout(of: Ramp.self).fields.last == RecordLayout.Field(name: "count", offset: 320, length: 4, scalar: .integer))
        #expect(shader.refusal(of: RecordLayout(of: Ramp.self), named: "ramp") == nil)
    }

    @Test func refusesARecordInAnotherLayoutThanItsShader() {
        let layouts: [(host: RecordLayout, refusal: RenderingError.Requirement?)] = [
            (RecordLayout(of: Glow.self), nil), (RecordLayout(of: Grown.self), .recordSize(binding: "glow", host: 48, shader: 32)),
            (RecordLayout(of: Table.self), .recordSize(binding: "glow", host: 16, shader: 32)),
            (RecordLayout(of: Swapped.self), .recordField(binding: "glow", host: "gain", shader: "count", offset: 0))
        ]
        layouts.forEach { host, refusal in #expect(Glow.shader.refusal(of: host, named: "glow") == refusal) }
    }

    @Test func refusesValuesOfAnotherKindOrSpacing() {
        func layout(_ type: MTLDataType, _ stride: Int) -> RecordLayout { RecordLayout(.init(type), stride: stride) }
        let packed = layout(.float3, 12)
        let accepted = [
            (RecordLayout(of: Float.self), layout(.float4, 16)), (RecordLayout(of: SIMD4<Float>.self), layout(.float, 4)), (RecordLayout(of: SIMD4<Float>.self), layout(.float4x4, 64)),
            (RecordLayout(of: SIMD3<Float>.self), layout(.float3x3, 48)), (RecordLayout(of: SIMD3<Float>.self), layout(.float3, 16)), (RecordLayout(of: SIMD4<Float16>.self), layout(.half4, 8)),
            (RecordLayout(of: Float.self), packed), (RecordLayout(of: Int32.self), layout(.uint, 4)),
            (RecordLayout(of: SIMD4<Float>.self), RecordLayout(.members([("tint", 0, .init(.float4))]), stride: 16))
        ]
        let refused = [
            (RecordLayout(of: Float.self), layout(.uint, 4)), (RecordLayout(of: UInt32.self), layout(.float, 4)), (RecordLayout(of: SIMD3<Float>.self), packed),
            (RecordLayout(of: SIMD4<Float>.self), layout(.half4, 8)), (RecordLayout(of: SIMD4<Float>.self), Glow.shader), (RecordLayout(of: UInt64.self), layout(.uint2, 8))
        ]
        accepted.forEach { host, shader in #expect(shader.refusal(of: host, named: "values") == nil, "\(host) as \(shader)") }
        refused.forEach { host, shader in #expect(shader.refusal(of: host, named: "values") != nil, "\(host) as \(shader)") }
    }

    @Test func takesOneValueLongerThanItsSlotAndRefusesTwo() {
        let packed = RecordLayout(.init(.uint3), stride: 12)
        let host = RecordLayout(of: SIMD3<UInt32>.self)
        #expect(packed.refusal(of: host, count: 1, named: "origin") == nil)
        #expect(packed.refusal(of: host, count: 2, named: "origins") == .recordField(binding: "origins", host: nil, shader: "", offset: 12))
    }

    @Test func takesAnAddressInTheFieldOfAHandle() {
        let shader = RecordLayout(.members([("rows", 0, .init(.pointer)), ("count", 8, .init(.uint))]), stride: 16)
        #expect(shader.refusal(of: RecordLayout(of: Table.self), named: "table") == nil)
    }

    @Test func findsTheHandleOfEachElementUnlessItIsNull() throws {
        let shader = RecordLayout(.members([("rows", 0, .init(.pointer)), ("count", 8, .init(.uint))]), stride: 16)
        let tables = [[Table(count: 1), Table(count: 2)], [Table(count: 1), Table(address: 1 << 40, count: 2)]]
        let held = try tables.map { rows in
            switch Pass.Argument.array(rows) {
            case .bytes(let bytes, _, _, _): shader.references(in: bytes)
            default: throw RenderingError.unmet(.requiredInput)
            }
        }
        #expect(held == [[], [.allocation]])
        #expect(shader.references(in: nil) == [.allocation])
    }
}
