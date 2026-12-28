using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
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

    extension(string name) {
        [Description("The name itself where nothing has it, else one with the first number from 2 on that is free. A copy can be numbered after the name of what it copies")]
        public string Unused(Func<string, bool> taken, string? numbered = null)
            => Enumerable.InfiniteSequence(2, 1).Select(number => string.Create(CultureInfo.InvariantCulture, $"{numbered ?? name} {number}")).Prepend(name).First(free => !taken(free));
    }
}
