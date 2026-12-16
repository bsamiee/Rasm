using BitFaster.Caching.Lru;
using NodaTime;

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MemoryAddress(int Capacity, Option<NodaTime.Duration> DefaultExpiry = default, Map<string, int> RegionCapacities = default) : StoreAddress {
    private static readonly NodaTime.Duration s_horizon = Horizon(NodaTime.Duration.FromDays(1));

    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => from valid in IO.lift(Fault.Unless(DefaultExpiry.ForAll(static span => span > NodaTime.Duration.Zero), DataReason.Invalid, this))
           from partitions in IO.lift(() => (
                   Fallback: new FavorWarmPartition(Capacity),
                   Regions: RegionCapacities.Select(static size => new FavorWarmPartition(size))))
               .MapFail(error => Fault.Of(DataReason.Invalid, this, inner: error))
           select (StoreInterpreter)new MemoryInterpreter(now, this, partitions.Fallback, partitions.Regions);

    internal BitFaster.Caching.Duration Lifetime(Option<CacheEntryPolicy> policy)
        => BitFaster.Caching.Duration.FromTimeSpan(NodaTime.Duration.Min(
            (policy.Bind(static entry => entry.Expiry) || DefaultExpiry).IfNone(s_horizon),
            s_horizon).ToTimeSpan());

    private static NodaTime.Duration Horizon(NodaTime.Duration span) {
        NodaTime.Duration doubled = span + span;
        return doubled <= NodaTime.Duration.FromTicks(TimeSpan.MaxValue.Ticks / 2)
            && BitFaster.Caching.Duration.FromTimeSpan(doubled.ToTimeSpan()) is var candidate
            && candidate > BitFaster.Caching.Duration.FromSeconds(0)
            && candidate + candidate is var twice && twice > candidate && twice + twice > twice
            ? Horizon(doubled)
            : span;
    }
}
