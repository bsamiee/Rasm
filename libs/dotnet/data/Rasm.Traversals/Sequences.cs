using System.Collections.Generic;
using System.Numerics;

namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Sequences {
    private static class After<T> where T : IComparisonOperators<T, T, bool> {
        internal static Comparer<T> Order { get; } = Comparer<T>.Create(static (sought, held) => held <= sought ? 1 : -1);
    }

    extension<T>(Seq<T> items) {
        public Seq<TResult> Offsets<TAt, TResult>(TAt seed, Func<TAt, T, TAt> step, Func<T, TAt, TResult> join) => items.Zip(items.Scan(seed, step), join);
    }

    extension<T>(ReadOnlySpan<T> sorted) where T : IComparisonOperators<T, T, bool> {
        public int UpperBound(T sought) => ~sorted.BinarySearch(sought, After<T>.Order);
    }
}
