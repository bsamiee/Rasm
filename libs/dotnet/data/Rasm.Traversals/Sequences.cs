using System.Collections.Generic;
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

    public static int LowerBound(int low, int high, Func<int, bool> accepts) {
        int middle = (int)(((long)low + high) >> 1);
        return low >= high ? low : accepts(middle) ? LowerBound(low, middle, accepts) : LowerBound(middle + 1, high, accepts);
    }

    public static float LowerBound(float low, float high, Func<float, bool> accepts) {
        return Value(LowerBound(Ordered(BitConverter.SingleToInt32Bits(low)), Ordered(BitConverter.SingleToInt32Bits(high)), index => accepts(Value(index))));

        static float Value(int index) => BitConverter.Int32BitsToSingle(Ordered(index));
        static int Ordered(int bits) => bits < 0 ? int.MinValue - bits : bits;
    }

    extension(string name) {
        public string Unused(Func<string, bool> taken, string? numbered = null)
            => Enumerable.InfiniteSequence(2, 1).Select(number => string.Create(CultureInfo.InvariantCulture, $"{numbered ?? name} {number}")).Prepend(name).First(free => !taken(free));
    }
}
