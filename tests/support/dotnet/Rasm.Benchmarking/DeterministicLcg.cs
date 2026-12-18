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
        float sample = raw * (float)Scale;
        return (sample switch { 1f => float.BitDecrement(1f), _ => sample }, next);
    }

    public (double Value, DeterministicLcg Next) NextSigned() => NextRange(-1d, 1d);

    public (double Value, DeterministicLcg Next) NextRange(double min, double max) {
        (uint raw, DeterministicLcg next) = NextUInt32();
        double weight = raw * Scale;
        double sample = (max - min) switch {
            0d => min,
            > double.NegativeInfinity and < double.PositiveInfinity and var width => min + width * weight,
            _ when double.IsFinite(min) && double.IsFinite(max) => double.FusedMultiplyAdd(min, 1d - weight, max * weight),
            _ when !double.IsFinite(min) => throw new ArgumentOutOfRangeException(nameof(min), min, "The starting bound must be finite."),
            _ => throw new ArgumentOutOfRangeException(nameof(max), max, "The ending bound must be finite."),
        };

        return (sample switch {
            _ when sample >= max && min < max => double.BitDecrement(max),
            _ when sample <= max && min > max => double.BitIncrement(max),
            _ => sample,
        }, next);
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
        uint width = (uint)((long)maxExclusive - minInclusive);
        return ((int)(minInclusive + raw % width), next);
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
        DeterministicLcg next = ShuffleInPlace(buffer.AsSpan());
        return (ImmutableCollectionsMarshal.AsImmutableArray(buffer), next);
    }

    public DeterministicLcg ShuffleInPlace<T>(Span<T> items) {
        DeterministicLcg cursor = this;
        for (int index = items.Length - 1; index > 0; index--) {
            (int swapAt, cursor) = cursor.NextInt(0, index + 1);
            (items[index], items[swapAt]) = (items[swapAt], items[index]);
        }

        return cursor;
    }
}
