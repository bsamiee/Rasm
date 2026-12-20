using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Digests;
using System.Buffers;
using System.Diagnostics.CodeAnalysis;
using System.IO.Compression;

namespace Rasm.RhinoCommon.Documents.Grasshopper;

// --- [MODELS] ----------------------------------------------------------------------------

public sealed class GrasshopperArchive : IEquatable<GrasshopperArchive> {
    private GrasshopperArchive(byte[] data) => (_data, CompressedDigest) = (data, ContentDigest.Compute(DigestKind.Sha256, data));

    private readonly byte[] _data;

    public ReadOnlyMemory<byte> Data => _data;

    public ContentDigest CompressedDigest { get; }

    public static Fin<GrasshopperArchive> FromBytes(ReadOnlySpan<byte> bytes) => Admitted(bytes.ToArray());

    public static Fin<GrasshopperArchive> FromBase64(string base64)
        => Try.lift(() => Convert.FromBase64String(base64)).Run()
            .MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(GrasshopperArchive), inner: error))
            .Bind(Admitted);

    public string ToBase64() => Convert.ToBase64String(_data);

    public Fin<ReadOnlyMemory<byte>> Inflate(int limit)
        => Fault.Unless(limit > 0, RhinoReason.OutOfRange, limit)
            .Bind(_ => Decompressed(limit).RunSafe())
            .MapFail(static error => error.IsExceptional ? Fault.Of(RhinoReason.Unreadable, typeof(GrasshopperArchive), inner: error) : error);

    private IO<ReadOnlyMemory<byte>> Decompressed(int limit)
        => (from source in use(Decompressor)
            from target in use(static () => new MemoryStream())
            from scratch in use(static () => MemoryPool<byte>.Shared.Rent())
            from bytes in Monad.recur(unit, _ => ReadChunk(source, target, scratch.Memory, limit)).As()
            select bytes).Bracket();

    private static IO<Next<Unit, ReadOnlyMemory<byte>>> ReadChunk(Stream source, MemoryStream target, Memory<byte> scratch, int limit)
        => from count in IO.lift(() => source.Read(scratch.Span[..(int)long.Min(scratch.Length, limit - target.Length + 1L)]))
           let total = target.Length + count
           from validated in IO.lift(Fault.Unless(total <= limit, RhinoReason.OutOfRange, (Limit: limit, Read: total)))
           from written in IO.lift(() => target.Write(scratch.Span[..count]))
           select count is 0 ? Next.Done<Unit, ReadOnlyMemory<byte>>(target.ToArray()) : Next.Loop<Unit, ReadOnlyMemory<byte>>(unit);

    public Fin<ContentDigest> InflatedDigest(int limit) => Inflate(limit).Map(static bytes => ContentDigest.Compute(DigestKind.Sha256, bytes.Span));

    public bool Equals([NotNullWhen(true)] GrasshopperArchive? other)
        => other is not null && CompressedDigest == other.CompressedDigest && _data.AsSpan().SequenceEqual(other._data);

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is GrasshopperArchive other && Equals(other);

    public override int GetHashCode() => CompressedDigest.GetHashCode();

    private static Fin<GrasshopperArchive> Admitted(byte[] data) => Fault.Unless(data.Length > 0, RhinoReason.Invalid, typeof(GrasshopperArchive)).Map(_ => new GrasshopperArchive(data));

    private Stream Decompressor()
        => _data is [0x1F, 0x8B, ..]
            ? new GZipStream(new MemoryStream(_data, writable: false), CompressionMode.Decompress)
            : new DeflateStream(new MemoryStream(_data, writable: false), CompressionMode.Decompress);
}
