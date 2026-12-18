using System.Runtime.InteropServices;

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct DeterministicLcg(uint State) {
    public const uint DefaultSeed = 42u;
    private const double Scale = 1d / (1L << (sizeof(uint) * 8));

    public (uint Value, DeterministicLcg Next) NextUInt32() {
        uint next = unchecked(State * 1_664_525u + 1_013_904_223u);
        return (next, new DeterministicLcg(next));
    }

    public (float Value, DeterministicLcg Next) NextSingle() {
        (uint raw, DeterministicLcg next) = NextUInt32();
        return ((float)(raw * Scale), next);
    }

    public (double Value, DeterministicLcg Next) NextSigned() => NextRange(-1d, 1d);

    public (double Value, DeterministicLcg Next) NextRange(double min, double max) {
        (uint raw, DeterministicLcg next) = NextUInt32();
        return (min + (max - min) * (raw * Scale), next);
    }

    public (T Value, DeterministicLcg Next) NextTriple<T>(double min, double max, Func<double, double, double, T> create) {
        (double x, DeterministicLcg first) = NextRange(min, max);
        (double y, DeterministicLcg second) = first.NextRange(min, max);
        (double z, DeterministicLcg next) = second.NextRange(min, max);
        return (create(x, y, z), next);
    }

    public (int Value, DeterministicLcg Next) NextInt(int minInclusive, int maxExclusive) {
        ArgumentOutOfRangeException.ThrowIfLessThanOrEqual(maxExclusive, minInclusive);
        (uint raw, DeterministicLcg next) = NextUInt32();
        return ((int)(minInclusive + raw % ((long)maxExclusive - minInclusive)), next);
    }

    public (ImmutableArray<T> Items, DeterministicLcg Next) Generate<T>(int count, Func<DeterministicLcg, int, (T Value, DeterministicLcg Next)> step) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        T[] items = GC.AllocateUninitializedArray<T>(count);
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
