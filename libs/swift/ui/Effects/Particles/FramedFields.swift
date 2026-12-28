internal import Algorithms
internal import Rendering
internal import ShadingLayout

// --- [VALUES] --------------------------------------------------------------------------

private let bases: [String: [Int]] = Dictionary(
    uniqueKeysWithValues: (1..<field_kind.added.rawValue).compactMap { number in
        field_kind(rawValue: number).map { kind -> (String, [Int]) in
            let members = unsafe UnsafeBufferPointer(start: field_kind_type(kind).pointee.members, count: field_kind_type(kind).pointee.member_count)
            return unsafe (String(cString: field_kind_type(kind).pointee.name), members.filter { member in member.kind == .basis }.map { member in Int(member.offset) })
        }
    })

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [Field] {
    internal func framed(over extent: SIMD2<Float>) -> [Field] { Array(flatMap { field in field.framed(over: extent) }.uniqued()) }
}

extension Field {
    private struct Contents {
        let isFramed: Bool
        let isShared: Bool

        func beside(_ other: Self) -> Self { Self(isFramed: isFramed || other.isFramed, isShared: isShared && other.isShared) }
    }

    private func below(over extent: SIMD2<Float>) -> [Field] {
        let record = record(over: extent)
        return record.fields + record.controls.map(\.following.field)
    }

    private func contents(over extent: SIMD2<Float>) -> Contents {
        let record = record(over: extent)
        let isDrawn = record.pictures.contains { picture in
            switch picture.source {
            case .content, .made: true
            case .texture, .file, .image: false
            }
        }
        let isLaid = bases[record.name, default: []].contains { offset in
            let basis = record.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            return basis == field_basis.frame.rawValue || basis == field_basis.side.rawValue
        }
        return below(over: extent).reduce(Contents(isFramed: isDrawn || isLaid, isShared: bases[record.name] != nil)) { held, next in held.beside(next.contents(over: extent)) }
    }

    fileprivate func framed(over extent: SIMD2<Float>) -> [Field] {
        let contents = contents(over: extent)
        return switch (contents.isFramed, contents.isShared) {
        case (false, _): []
        case (true, true): [self]
        case (true, false): below(over: extent).flatMap { field in field.framed(over: extent) }
        }
    }
}
