using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RowOrdering {
    extension(KernelRows rows) {
        public KernelRows Sorted(int first = 0, int last = sizeof(uint) * 8, bool descending = false, Option<KernelRows> count = default)
            => PlannedOperation.Of(nameof(Planners.scheduling_sort_plan), new scheduling_sort {
                capacity = (uint)rows.Count, first = (uint)first, last = (uint)last, descending = descending.Flag,
            }, scheduling_sort_role.sorted, [(scheduling_sort_role.pairs, rows), (scheduling_sort_role.count, PlannedSource.Of(count))])
                .Run(PixelExtent.Single, version: None, KernelOutput.Rows.Of<(uint Key, uint Value)>(rows.Count)).Rows();

        public (KernelRows Sorted, KernelRows Starts) Indexed(int buckets, Option<KernelRows> count = default) {
            KernelRun run = PlannedOperation.Of(nameof(Planners.scheduling_index_plan), _ => new scheduling_index { capacity = (uint)rows.Count, buckets = (uint)buckets },
                [scheduling_index_role.sorted, scheduling_index_role.starts], [(scheduling_index_role.pairs, rows), (scheduling_index_role.count, PlannedSource.Of(count))])
                .Run(PixelExtent.Single, version: None, KernelOutput.Rows.Of<(uint Bucket, uint Item)>(rows.Count), KernelOutput.Rows.Of<uint>(buckets + 1));
            return (run.Rows(), run.Rows(1));
        }

        public KernelRows PrefixSums(Option<KernelRows> count = default) => rows.Scanned(count, places: false).Rows();

        public (KernelRows Sums, KernelRows Places) Compacted(Option<KernelRows> count = default) {
            KernelRun run = rows.Scanned(count, places: true);
            return (run.Rows(), run.Rows(1));
        }

        public KernelRows ListRanks(Option<KernelRows> count = default)
            => PlannedOperation.Of(nameof(Planners.scheduling_list_plan), new scheduling_list { capacity = (uint)rows.Count },
                scheduling_list_role.ranks, [(scheduling_list_role.links, rows), (scheduling_list_role.count, PlannedSource.Of(count))])
                .Run(PixelExtent.Single, version: None, KernelOutput.Rows.Of<scheduling_list_rank>(rows.Count)).Rows();

        private KernelRun Scanned(Option<KernelRows> count, bool places) {
            KernelOutput.Rows sums = KernelOutput.Rows.Of<uint>(rows.Count + 1);
            Seq<scheduling_sum_role> written = places ? [scheduling_sum_role.sums, scheduling_sum_role.places] : [scheduling_sum_role.sums];
            return PlannedOperation.Of(nameof(Planners.scheduling_sum_plan), _ => new scheduling_sum { capacity = (uint)rows.Count },
                written, [(scheduling_sum_role.values, rows), (scheduling_sum_role.count, PlannedSource.Of(count))])
                .Run(PixelExtent.Single, version: None, places ? [sums, KernelOutput.Rows.Of<uint>(rows.Count)] : [sums]);
        }
    }
}
