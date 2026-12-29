public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLBuffer {
    package func sortPairs(at starts: [Int] = [0], count: Int, descending: Bool = false) -> [Pass] {
        let sort = scheduling_sort(capacity: UInt32(count), first: 0, last: UInt32(UInt32.bitWidth), descending: descending ? 1 : 0)
        return starts.map { start in
            let place = Pass.Plan.Resource.buffer(self, offset: start)
            return .plan(Pass.Plan(unsafe scheduling_sort_plan, sort, reading: [scheduling_sort_role.pairs: place], writing: [.sorted: place], library: .rendering))
        }
    }
}

extension imaging_row_sort {
    public init(by lane: Int32, descending: Bool = false) { self.init(channel: descending ? -1 - lane : 1 + lane) }

    public func plan(of table: any MTLTexture, by keys: (any MTLTexture)? = nil, into sorted: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_row_sort_plan, self, sampling: [imaging_row_sort_role.table: table, .keys: keys], writing: [.sorted: sorted])
    }
}
