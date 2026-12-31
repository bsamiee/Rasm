internal import Encoding
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_row_sort {
    public init(by lane: Int32, descending: Bool = false) throws(RenderingError) {
        try RenderingError.require((0..<Int32(SIMD4<Float>.scalarCount)).contains(lane), .parameters)
        self.init(channel: descending ? -1 - lane : 1 + lane)
    }

    public func plan(of table: any MTLTexture, by keys: (any MTLTexture)? = nil, into sorted: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_row_sort_plan, self, sampling: [imaging_row_sort_role.table: table, .keys: keys], writing: [.sorted: sorted])
    }
}
