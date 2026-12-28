public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum ImageSorting: Sendable {
    package static func pairs(in keys: any MTLBuffer, at starts: [Int] = [0], count: Int, descending: Bool = false) -> [Pass] {
        let sort = scheduling_sort(capacity: UInt32(count), first: 0, last: UInt32(UInt32.bitWidth), descending: descending ? 1 : 0)
        return starts.map { start in
            let place = Pass.Plan.Resource.buffer(keys, offset: start)
            return .plan(Pass.Plan(unsafe scheduling_sort_plan, sort, reading: [scheduling_sort_role.pairs: place], writing: [.sorted: place], library: .rendering))
        }
    }
}

extension imaging_row_sort {
    public init(by lane: Int32, descending: Bool = false) { self.init(channel: descending ? -1 - lane : 1 + lane) }

    public func plan(of table: any MTLTexture, by keys: (any MTLTexture)? = nil, into sorted: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_row_sort_role: Pass.Plan.Resource?] = [.table: .texture(table), .keys: keys.map { .texture($0) }]
        return Pass.Plan(unsafe imaging_row_sort_plan, self, reading: reading, writing: [.sorted: .texture(sorted)], library: .imaging)
    }
}
