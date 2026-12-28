using System.Runtime.InteropServices;

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct DeterministicLcg(uint State) {
    public const uint DefaultSeed = 42u;

    // --- [NUMBERS]

    public (uint Value, DeterministicLcg Next) NextUInt32() {
        uint next = unchecked(State * 1_664_525u + 1_013_904_223u);
        return (next, new(next));
    }

    public (float Value, DeterministicLcg Next) NextSingle() {
        (uint raw, DeterministicLcg next) = NextUInt32();
        return (float.ScaleB(raw >> 8, -24), next);
    }

    public (double Value, DeterministicLcg Next) NextRange(double min, double max) {
        (uint raw, DeterministicLcg next) = NextUInt32();
        return (double.Lerp(min, max, double.ScaleB(raw, -32)), next);
    }

    public (T Value, DeterministicLcg Next) NextTriple<T>(double min, double max, Func<double, double, double, T> create) {
        (double x, DeterministicLcg first) = NextRange(min, max);
        (double y, DeterministicLcg second) = first.NextRange(min, max);
        (double z, DeterministicLcg next) = second.NextRange(min, max);
        return (create(x, y, z), next);
    }

    public (int Value, DeterministicLcg Next) NextInt(int minInclusive, int maxExclusive) {
        (uint raw, DeterministicLcg next) = NextUInt32();
        return ((int)(minInclusive + (long)(((ulong)raw * (uint)((long)maxExclusive - minInclusive)) >> 32)), next);
    }

    // --- [COLLECTIONS]

    public (ImmutableArray<T> Items, DeterministicLcg Next) Generate<T>(int count, Func<DeterministicLcg, int, (T Value, DeterministicLcg Next)> step) {
        T[] items = new T[count];
        DeterministicLcg next = Generate(items.AsSpan(), step);
        return (ImmutableCollectionsMarshal.AsImmutableArray(items), next);
    }

    public DeterministicLcg Generate<T>(Span<T> destination, Func<DeterministicLcg, int, (T Value, DeterministicLcg Next)> step) {
        DeterministicLcg cursor = this;
        for (int index = 0; index < destination.Length; index++)
            (destination[index], cursor) = step(cursor, index);

        return cursor;
    }

    public (ImmutableArray<T> Shuffled, DeterministicLcg Next) Shuffle<T>(ReadOnlySpan<T> items) {
        T[] buffer = items.ToArray();
        DeterministicLcg cursor = this;
        for (int index = buffer.Length - 1; index > 0; index--) {
            (int swapAt, cursor) = cursor.NextInt(0, index + 1);
            (buffer[index], buffer[swapAt]) = (buffer[swapAt], buffer[index]);
        }

        return (ImmutableCollectionsMarshal.AsImmutableArray(buffer), cursor);
    }
}
