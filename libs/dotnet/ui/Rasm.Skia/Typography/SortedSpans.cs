using System.Collections.Generic;
using System.Numerics;

namespace Rasm.Skia.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SortedSpans {
    private static class After<T> where T : IComparisonOperators<T, T, bool> {
        internal static Comparer<T> Order { get; } = Comparer<T>.Create(static (sought, held) => held <= sought ? 1 : -1);
    }

    extension<T>(ReadOnlySpan<T> sorted) where T : IComparisonOperators<T, T, bool> {
        internal int UpperBound(T sought) => ~sorted.BinarySearch(sought, After<T>.Order);
    }
}
