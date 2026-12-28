using System.ComponentModel;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("Ordering on the GPU. A count, where given, is one unsigned 32-bit word that says how many rows are in use")]
public static class RowOrdering {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(1, 1).ThrowIfFail();

    extension(KernelRows rows) {
        [Description("Stable order of pairs of unsigned 32-bit words by the first, keeping the second with it. The first bit counts and the last is just past the bits compared")]
        public KernelRows Sorted(int first = 0, int last = sizeof(uint) * 8, bool descending = false, Option<KernelRows> count = default)
            => PlannedOperation.Of(nameof(Planners.scheduling_sort_plan), new scheduling_sort {
                capacity = (uint)rows.Count, first = (uint)first, last = (uint)last, descending = descending.Flag,
            }, scheduling_sort_role.sorted, [(scheduling_sort_role.pairs, rows), (scheduling_sort_role.count, PlannedSource.Of(count))])
                .Run(s_extent, version: None, KernelOutput.Rows.Of<(uint Key, uint Value)>(rows.Count)).Rows();

        [Description("Pairs of unsigned 32-bit words by bucket, and the first place of each bucket plus the end. A bucket number equal to the number of buckets sorts past the end")]
        public (KernelRows Sorted, KernelRows Starts) Indexed(int buckets, Option<KernelRows> count = default) {
            KernelRun run = PlannedOperation.Of(nameof(Planners.scheduling_index_plan), _ => new scheduling_index { capacity = (uint)rows.Count, buckets = (uint)buckets },
                [scheduling_index_role.sorted, scheduling_index_role.starts], [(scheduling_index_role.pairs, rows), (scheduling_index_role.count, PlannedSource.Of(count))])
                .Run(s_extent, version: None, KernelOutput.Rows.Of<(uint Bucket, uint Item)>(rows.Count), KernelOutput.Rows.Of<uint>(buckets + 1));
            return (run.Rows(), run.Rows(1));
        }

        [Description("Sum of the unsigned 32-bit words before each row, with the total after the last")]
        public KernelRows PrefixSums(Option<KernelRows> count = default) => rows.Scanned(count, places: false).Rows();

        [Description("For a column of 32-bit zeros and ones, the sum before each row, then the total, and the row numbers of the ones in order")]
        public (KernelRows Sums, KernelRows Places) Compacted(Option<KernelRows> count = default) {
            KernelRun run = rows.Scanned(count, places: true);
            return (run.Rows(), run.Rows(1));
        }

        [Description("Follow each unsigned 32-bit row number to the end (all bits set) or around a cycle. Each answer holds the remaining link, last row, lowest row and distance to the end or the lowest row of the cycle")]
        public KernelRows ListRanks(Option<KernelRows> count = default)
            => PlannedOperation.Of(nameof(Planners.scheduling_list_plan), new scheduling_list { capacity = (uint)rows.Count },
                scheduling_list_role.ranks, [(scheduling_list_role.links, rows), (scheduling_list_role.count, PlannedSource.Of(count))])
                .Run(s_extent, version: None, KernelOutput.Rows.Of<scheduling_list_rank>(rows.Count)).Rows();

        private KernelRun Scanned(Option<KernelRows> count, bool places) {
            KernelOutput.Rows sums = KernelOutput.Rows.Of<uint>(rows.Count + 1);
            Seq<scheduling_sum_role> written = places ? [scheduling_sum_role.sums, scheduling_sum_role.places] : [scheduling_sum_role.sums];
            return PlannedOperation.Of(nameof(Planners.scheduling_sum_plan), _ => new scheduling_sum { capacity = (uint)rows.Count },
                written, [(scheduling_sum_role.values, rows), (scheduling_sum_role.count, PlannedSource.Of(count))])
                .Run(s_extent, version: None, places ? [sums, KernelOutput.Rows.Of<uint>(rows.Count)] : [sums]);
        }
    }
}
