namespace Rasm.UI.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SeqOffsets {
    extension<T>(Seq<T> items) {
        internal Seq<TResult> Offsets<TAt, TResult>(TAt seed, Func<TAt, T, TAt> step, Func<T, TAt, TResult> join) => items.Zip(items.Scan(seed, step), join);
    }
}
