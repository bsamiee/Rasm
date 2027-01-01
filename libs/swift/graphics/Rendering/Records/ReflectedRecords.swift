internal import Containers
internal import Encoding
@unsafe @preconcurrency internal import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class ReflectedRecords: Sendable {
    private struct Entry: Sendable {
        let binding: any MTLBufferBinding
        let layout: RecordLayout
        var accepted: (host: RecordLayout, count: Int)?
    }

    private let entries: Mutex<BoundedCache<ObjectIdentifier, Entry>>

    init(limit: Int = PipelineLibrary.CacheLimits().reflection) { entries = Mutex(BoundedCache(capacity: limit)) }

    func layout(of binding: any MTLBufferBinding, holding host: RecordLayout?, bytes: Int) throws(RenderingError) -> RecordLayout {
        let key = ObjectIdentifier(binding)
        let entry = entries.value(forKey: key) { Entry(binding: binding, layout: RecordLayout(binding)) }
        let shader = entry.layout
        try RenderingError.require(bytes >= shader.stride, .recordSize(binding: binding.name, host: bytes, shader: shader.stride))
        try host.map { host throws(RenderingError) in
            try host.refusal.map(RenderingError.refused)?.raise()
            try RenderingError.require(shader.stride > 0 && host.stride > 0 && bytes.isMultiple(of: host.stride), .region)
            let count = bytes / shader.stride
            switch entry.accepted {
            case let known? where known.host == host && count <= known.count: return
            default:
                try shader.refusal(of: host, count: count, named: binding.name).map(RenderingError.unmet)?.raise()
                let accepted = Entry(binding: binding, layout: shader, accepted: (host, count))
                extendLifetime(entries.withLock { entries in entries.insert(accepted, forKey: key).displaced })
            }
        }
        return shader
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecordLayout {
    private static let numbers: [MTLDataType: Self] = {
        let families: [(scalar: Scalar, width: Int, types: [MTLDataType])] = [
            (.real, 4, [.float, .float2, .float3, .float4]), (.real, 2, [.half, .half2, .half3, .half4]), (.opaque, 2, [.bfloat, .bfloat2, .bfloat3, .bfloat4]),
            (.whole(Int32.self), 4, [.int, .int2, .int3, .int4]), (.whole(UInt32.self), 4, [.uint, .uint2, .uint3, .uint4]), (.whole(Int16.self), 2, [.short, .short2, .short3, .short4]),
            (.whole(UInt16.self), 2, [.ushort, .ushort2, .ushort3, .ushort4]), (.whole(Int8.self), 1, [.char, .char2, .char3, .char4]), (.whole(UInt8.self), 1, [.uchar, .uchar2, .uchar3, .uchar4]),
            (.integer(0...1), 1, [.bool, .bool2, .bool3, .bool4]), (.whole(Int64.self), 8, [.long, .long2, .long3, .long4]), (.whole(UInt64.self), 8, [.ulong, .ulong2, .ulong3, .ulong4])
        ]
        let matrices: [(width: Int, columns: [[MTLDataType]])] = [
            (4, [[.float2x2, .float2x3, .float2x4], [.float3x2, .float3x3, .float3x4], [.float4x2, .float4x3, .float4x4]]),
            (2, [[.half2x2, .half2x3, .half2x4], [.half3x2, .half3x3, .half3x4], [.half4x2, .half4x3, .half4x4]])
        ]
        let vectors = families.flatMap { scalar, width, types in types.enumerated().map { index, type in (type, Self(scalar, width: width, count: index + 1)) } }
        let columns = matrices.flatMap { width, columns in
            columns.enumerated().flatMap { index, types in
                types.enumerated().map { row, type in (type, Self(repeating: Self(.real, width: width, count: row + 2), count: index + 2, stride: (row + 2).nextPowerOfTwo * width)) }
            }
        }
        return Dictionary(uniqueKeysWithValues: vectors + columns)
    }()

    init(_ type: MTLDataType, structure: MTLStructType? = nil, array: MTLArrayType? = nil, stride: Int = 0) {
        self =
            switch (type, structure, array) {
            case (.struct, let structure?, _):
                Self(
                    members: structure.members.map { member in
                        Member(name: member.name, offset: member.offset, layout: Self(member.dataType, structure: member.structType(), array: member.arrayType()))
                    }, stride: stride)
            case (.array, _, let array?):
                Self(repeating: Self(array.elementType, structure: array.elementStructType(), array: array.element(), stride: array.stride), count: array.arrayLength, stride: array.stride)
            case (.struct, nil, _), (.array, _, nil), (.none, _, _): Self(.unreflected, width: 0)
            case (.sampler, _, _): Self(.sampler, width: MemoryLayout<MTLResourceID>.size)
            case (.pointer, _, _), (.texture, _, _), (.visibleFunctionTable, _, _), (.intersectionFunctionTable, _, _), (.primitiveAccelerationStructure, _, _), (.instanceAccelerationStructure, _, _),
                (.tensor, _, _), (.indirectCommandBuffer, _, _), (.renderPipeline, _, _), (.computePipeline, _, _):
                Self(.allocation, width: MemoryLayout<MTLResourceID>.size)
            default: Self.numbers[type] ?? Self(.opaque, width: 0)
            }
    }

    init(_ binding: any MTLBufferBinding) {
        let pointer = binding.bufferPointerType
        let type = binding.bufferDataType == .none ? pointer?.elementType ?? .none : binding.bufferDataType
        let (structure, array) = (binding.bufferStructType ?? pointer?.elementStructType(), pointer?.elementArrayType())
        let repeated = type == .array ? array : nil
        let stride = repeated?.stride ?? binding.bufferDataSize
        let element =
            repeated.map { array in Self(array.elementType, structure: array.elementStructType(), array: array.element(), stride: stride) } ?? Self(type, structure: structure, stride: stride)
        let isUnstated = pointer?.elementIsArgumentBuffer == true && type != .struct && type != .array && element.references(in: nil).isEmpty
        let stated = isUnstated ? Self(.unreflected, width: 0) : element
        self.init(size: stride, stride: stride, alignment: binding.bufferAlignment, isRecord: stated.isRecord, fields: stated.fields)
    }
}
