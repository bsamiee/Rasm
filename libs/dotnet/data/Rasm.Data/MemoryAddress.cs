using BitFaster.Caching.Lru;
using NodaTime;

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MemoryAddress(int Capacity, Option<NodaTime.Duration> DefaultExpiry = default, Map<string, int> RegionCapacities = default) : StoreAddress {
    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => from valid in IO.lift(Fault.Unless(DefaultExpiry.ForAll(static span => span > NodaTime.Duration.Zero), DataReason.Invalid, this))
           from partitions in IO.lift(() => (
                   Fallback: new FavorWarmPartition(Capacity),
                   Regions: RegionCapacities.Select(static size => new FavorWarmPartition(size))))
               .MapFail(error => Fault.Of(DataReason.Invalid, this, inner: error))
           select (StoreInterpreter)new MemoryInterpreter(now, DefaultExpiry, partitions.Fallback, partitions.Regions);
}
