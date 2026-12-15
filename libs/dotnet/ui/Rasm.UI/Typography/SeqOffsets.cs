using System.Collections.Generic;
using SuperLinq;

namespace Rasm.UI.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SeqOffsets {
    extension<T>(Seq<T> items) {
        internal IEnumerable<TResult> Offsets<TAt, TResult>(TAt seed, Func<TAt, T, TAt> step, Func<T, TAt, TResult> join)
            => items.AsEnumerable().Zip(SuperEnumerable.Scan(items.AsEnumerable(), seed, step), join);
    }
}
