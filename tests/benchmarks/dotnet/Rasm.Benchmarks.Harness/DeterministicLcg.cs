using System.Runtime.InteropServices;

namespace Rasm.Benchmarks.Harness;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct DeterministicLcg(uint State) {

    // --- [TRANSITIONS]

    private const uint Multiplier = 1_664_525u;
    private const uint Increment = 1_013_904_223u;
    private const double Scale = 1d / 4_294_967_296d;

    public (uint Value, DeterministicLcg Next) NextUInt32() =>
        unchecked((State * Multiplier) + Increment) switch {
            var next => (next, new DeterministicLcg(next)),
        };

    public (double Value, DeterministicLcg Next) NextUnit() =>
        NextUInt32() switch {
            var (raw, next) => (raw * Scale, next),
        };

    public (float Value, DeterministicLcg Next) NextSingle() =>
        NextUnit() switch {
            var (value, next) => ((float)value, next),
        };

    public (double Value, DeterministicLcg Next) NextSigned() => NextRange(-1d, 1d);

    public (double Value, DeterministicLcg Next) NextRange(double min, double max) =>
        NextUnit() switch {
            var (unitValue, next) => (min + ((max - min) * unitValue), next),
        };

    public (int Value, DeterministicLcg Next) NextInt(int minInclusive, int maxExclusive) {
        ArgumentOutOfRangeException.ThrowIfLessThanOrEqual(maxExclusive, minInclusive);
        (uint raw, DeterministicLcg next) = NextUInt32();
        return ((int)(minInclusive + (raw % ((long)maxExclusive - minInclusive))), next);
    }

    // --- [COLLECTIONS]

    public (ImmutableArray<T> Items, DeterministicLcg Next) Generate<T>(int count, Func<DeterministicLcg, int, (T Value, DeterministicLcg Next)> step) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        T[] items = GC.AllocateUninitializedArray<T>(count);
        DeterministicLcg cursor = this;
        for (int index = 0; index < count; index++)
            (items[index], cursor) = step(cursor, index);
        return (ImmutableCollectionsMarshal.AsImmutableArray(items), cursor);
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
