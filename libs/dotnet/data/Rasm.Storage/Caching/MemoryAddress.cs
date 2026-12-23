using BitFaster.Caching.Lru;
using NodaTime;

namespace Rasm.Storage.Caching;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MemoryAddress(int Capacity, Option<NodaTime.Duration> DefaultExpiry = default, Map<string, int> RegionCapacities = default) : StoreAddress {
    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => from valid in IO.lift(Fault.Unless(DefaultExpiry.ForAll(static span => span > NodaTime.Duration.Zero), StorageReason.Invalid, this))
           from partitions in IO.lift(() => (
                   Fallback: new FavorWarmPartition(Capacity),
                   Regions: RegionCapacities.Select(static size => new FavorWarmPartition(size))))
               .MapFail(error => Fault.Of(StorageReason.Invalid, this, inner: error))
           select (StoreInterpreter)new MemoryInterpreter(now, DefaultExpiry, partitions.Fallback, partitions.Regions);
}
