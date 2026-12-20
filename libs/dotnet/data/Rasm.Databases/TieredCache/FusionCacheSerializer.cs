using Nerdbank.MessagePack;
using Rasm.Storage.Serialization;
using ZiggyCreatures.Caching.Fusion.Internals;
using ZiggyCreatures.Caching.Fusion.Internals.Distributed;
using ZiggyCreatures.Caching.Fusion.Serialization;
using ZiggyCreatures.Caching.Fusion.Serialization.SystemTextJson;

[assembly: TypeShapeExtension(typeof(FusionCacheEntryMetadata), Marshaler = typeof(Rasm.Databases.TieredCache.MetadataMarshaler))]

namespace Rasm.Databases.TieredCache;

// --- [SERIALIZATION] -------------------------------------------------------------------

internal sealed class MetadataMarshaler : IMarshaler<FusionCacheEntryMetadata, (bool Stale, long? Eager, string? ETag, long? Modified, long? Size, byte? Priority)?> {
    public (bool Stale, long? Eager, string? ETag, long? Modified, long? Size, byte? Priority)? Marshal(FusionCacheEntryMetadata? value)
        => value is null ? null : (value.IsStale, value.EagerExpirationTimestamp, value.ETag, value.LastModifiedTimestamp, value.Size, value.Priority);

    public FusionCacheEntryMetadata? Unmarshal((bool Stale, long? Eager, string? ETag, long? Modified, long? Size, byte? Priority)? value)
        => value is { } entry ? new(entry.Stale, entry.Eager, entry.ETag, entry.Modified, entry.Size, entry.Priority) : null;
}

[GenerateShapeFor<FusionCacheDistributedEntry<EncodedBytes>>]
[GenerateShapeFor<FusionCacheDistributedEntry<long>>]
internal sealed partial class FusionCacheSerializer(
    FusionCacheSystemTextJsonSerializer fallback,
    bool binaryTags) : IFusionCacheSerializer {
    private static readonly MessagePackSerializer s_serializer = new() { SerializeDefaultValues = SerializeDefaultValuesPolicy.Required };

    private ITypeShape<T>? Shape<T>()
        => typeof(T) == typeof(FusionCacheDistributedEntry<EncodedBytes>)
            || (binaryTags && typeof(T) == typeof(FusionCacheDistributedEntry<long>))
            ? GeneratedTypeShapeProvider.GetTypeShape<T>()
            : null;

    public byte[] Serialize<T>(T? obj)
        => Shape<T>() is { } shape ? s_serializer.Serialize(in obj, shape, CancellationToken.None) : fallback.Serialize(obj);

    public T? Deserialize<T>(byte[] data)
        => Shape<T>() is { } shape ? s_serializer.Deserialize(data, shape, CancellationToken.None) : fallback.Deserialize<T>(data);

    public ValueTask<byte[]> SerializeAsync<T>(T? obj, CancellationToken token = default)
        => Shape<T>() is { } shape ? new(s_serializer.Serialize(in obj, shape, token)) : fallback.SerializeAsync(obj, token);

    public ValueTask<T?> DeserializeAsync<T>(byte[] data, CancellationToken token = default)
        => Shape<T>() is { } shape ? new(s_serializer.Deserialize(data, shape, token)) : fallback.DeserializeAsync<T>(data, token);
}
