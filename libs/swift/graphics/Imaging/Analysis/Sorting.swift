@unsafe @preconcurrency package import Metal
package import Rendering
internal import SchedulingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum ImageSorting: Sendable {
    package static func pairs(in keys: any MTLBuffer, at starts: [Int] = [0], count: Int, descending: Bool = false) -> [Pass] {
        let sort = scheduling_sort(capacity: UInt32(count), first: 0, last: UInt32(UInt32.bitWidth), descending: descending ? 1 : 0)
        return starts.map { start in
            let place = Pass.Plan.Resource.buffer(keys, offset: start)
            return .plan(Pass.Plan(scheduling_sort_plan, sort, reading: [scheduling_sort_role.pairs: place], writing: [.sorted: place], library: .rendering))
        }
    }
}
