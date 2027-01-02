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

    public static T LowerBound<T>(T low, T high, Func<T, bool> accepts) where T : IBinaryInteger<T> {
        T middle = (low & high) + ((low ^ high) >> 1);
        return low >= high ? low : accepts(middle) ? LowerBound(low, middle, accepts) : LowerBound(middle + T.One, high, accepts);
    }

    public static float LowerBound(float low, float high, Func<float, bool> accepts) {
        return Value(LowerBound(Ordered(BitConverter.SingleToInt32Bits(low)), Ordered(BitConverter.SingleToInt32Bits(high)), index => accepts(Value(index))));

        static float Value(int index) => BitConverter.Int32BitsToSingle(Ordered(index));
    }

    public static double LowerBound(double low, double high, Func<double, bool> accepts) {
        return Value(LowerBound(Ordered(BitConverter.DoubleToInt64Bits(low)), Ordered(BitConverter.DoubleToInt64Bits(high)), index => accepts(Value(index))));

        static double Value(long index) => BitConverter.Int64BitsToDouble(Ordered(index));
    }

    private static T Ordered<T>(T bits) where T : IBinaryInteger<T>, IMinMaxValue<T> => T.IsNegative(bits) ? T.MinValue - bits : bits;

    extension(string name) {
        public string Unused(Func<string, bool> taken, string? numbered = null)
            => Enumerable.InfiniteSequence(2, 1).Select(number => string.Create(CultureInfo.InvariantCulture, $"{numbered ?? name} {number}")).Prepend(name).First(free => !taken(free));
    }
}
