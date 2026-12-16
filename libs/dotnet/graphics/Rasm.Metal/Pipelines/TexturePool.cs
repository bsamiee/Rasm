using System.Collections.Generic;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using TinyEXR;

namespace Rasm.Metal.Pipelines;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct TextureKey(Type Kind, UInt128 Digest, UInt128 Content = default) {
    internal static TextureKey Pass(UInt128 digest) => new(typeof(Node), digest);
}

internal sealed record CacheEntry(IMTLTexture Texture, int Holds, long Use);

internal readonly record struct SpareShape(
    nuint Length, MTLPixelFormat Format = default, MTLTextureType Type = default, MTLTextureUsage Usage = default, nuint Width = 0, nuint Height = 0, MTLStorageMode Storage = default) {
    internal static SpareShape Of(MTLTextureDescriptor texture)
        => new(texture.ArrayLength, texture.PixelFormat, texture.TextureType, texture.Usage, texture.Width, texture.Height, texture.StorageMode);

    internal static SpareShape Of(IMTLTexture texture)
        => new(texture.ArrayLength, texture.PixelFormat, texture.TextureType, texture.Usage, texture.Width, texture.Height, texture.StorageMode);
}

public readonly record struct TextureShape(PixelExtent Extent, MTLPixelFormat Format, MTLTextureUsage Usage);

internal enum ClaimState {
    Open = 0,
    Committed = 1,
    Released = 2,
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class TextureLease : IDisposable {
    private Allocation? _allocation;

    internal TextureLease(IMTLTexture texture, TextureShape shape, Func<IMTLTexture, Unit> returned)
        : this(texture, shape, new Allocation(texture, returned)) { }

    private TextureLease(IMTLTexture texture, TextureShape shape, Allocation allocation)
        => (Texture, Shape, _allocation) = (texture, shape, allocation);

    public IMTLTexture Texture { get; }
    public TextureShape Shape { get; }

    public static Fin<TextureLease> Lent(IMTLTexture texture)
        => PixelExtent.Validated((int)texture.Width, (int)texture.Height).Map(extent => new TextureLease(texture, new TextureShape(extent, texture.PixelFormat, texture.Usage), static _ => unit));

    public Option<TextureLease> Retain()
        => Volatile.Read(ref _allocation) is { } held && held.Acquire() ? Some(new TextureLease(Texture, Shape, held)) : None;

    public IMTLTexture Reading(IMTLCommandQueue queue)
        => Volatile.Read(ref _allocation) is { } held && held.Acquire() ? held.Reading(queue) : throw new ObjectDisposedException(nameof(TextureLease));

    public void Dispose() => Interlocked.Exchange(ref _allocation, null)?.Release();

    private sealed class Allocation(IMTLTexture texture, Func<IMTLTexture, Unit> returned) {
        private readonly Atom<Seq<IMTLCommandQueue>> _readers = Atom(Seq<IMTLCommandQueue>());
        private int _refs = 1;
        private int _pending;

        internal bool Acquire() => Change(1) > 0;

        internal void Release() => ignore(Change(-1) is 1 ? Drained(_readers.Value) : unit);

        private int Change(int delta) {
            int current = Volatile.Read(ref _refs);
            while (current > 0 && (long)current + delta <= int.MaxValue) {
                int observed = Interlocked.CompareExchange(ref _refs, current + delta, current);
                if (observed == current)
                    return current;
                current = observed;
            }

            return 0;
        }

        internal IMTLTexture Reading(IMTLCommandQueue queue) {
            try {
                ignore(_readers.Swap(held => held.Exists(reader => reader.Handle == queue.Handle) ? held : held.Add(queue)));
                return texture;
            } finally {
                Release();
            }
        }

        private Unit Drained(Seq<IMTLCommandQueue> readers) {
            Volatile.Write(ref _pending, readers.Count + 1);
            readers.Iter(queue => {
                using IMTLCommandBuffer marker = Optional(queue.CommandBuffer()).ToFin(Fault.Of(MetalReason.Refused, nameof(IMTLCommandQueue.CommandBuffer))).ThrowIfFail();
                marker.AddCompletedHandler(_ => Settled());
                marker.Commit();
            });
            return Settled();
        }

        private Unit Settled() => Interlocked.Decrement(ref _pending) is 0 ? returned(texture) : unit;
    }
}

internal sealed class PoolClaim(TexturePool textures) {
    private readonly Dictionary<TextureKey, IMTLTexture> _held = [];
    private readonly Dictionary<TextureKey, IMTLTexture> _made = [];
    private readonly List<(SpareShape Shape, IMTLResource Resource)> _transient = [];
    private ClaimState _state;

    // --- [TEXTURES]

    internal Option<IMTLTexture> Found(TextureKey key)
        => _made.TryGetValue(key, out IMTLTexture? found) || _held.TryGetValue(key, out found) ? Some(found) : textures.Held(key).Map(texture => _held[key] = texture);

    internal IMTLTexture Made(TextureKey key, IMTLTexture texture) => _made[key] = texture;

    internal Fin<IMTLTexture> Texture(PixelExtent extent, int channels)
        => TexturePool.Bounded(extent).Bind(bounded => {
            using MTLTextureDescriptor descriptor = TexturePool.Described(bounded, channels / 4, MTLStorageMode.Private);
            return Texture(descriptor);
        });

    internal Fin<IMTLTexture> Texture(MTLTextureDescriptor descriptor) => Rented(SpareShape.Of(descriptor), () => textures.Allocated(descriptor));

    internal Fin<IMTLBuffer> Buffer(nuint length) => Rented(new SpareShape(length), () => textures.Private(length));

    private Fin<T> Rented<T>(SpareShape shape, Func<Fin<T>> made) where T : class, IMTLResource
        => textures.Spare<T>(shape).Match(Some: Fin.Succ, None: made).Map(resource => {
            _transient.Add((shape, resource));
            return resource;
        });

    // --- [LIFECYCLE]

    internal Unit Began() => ignore(Interlocked.CompareExchange(ref _state, ClaimState.Committed, ClaimState.Open));

    internal Unit Completed(bool succeeded)
        => (Interlocked.Exchange(ref _state, ClaimState.Released), succeeded) switch {
            (ClaimState.Released, _) => unit,
            (_, true) => textures.Released(_held.Keys, kept: _made, spared: _transient, dropped: []),
            (_, false) => textures.Released(_held.Keys, kept: [], spared: [], dropped: Owned),
        };

    internal Option<Unit> Dropped(bool joined)
        => Interlocked.CompareExchange(ref _state, ClaimState.Released, ClaimState.Open) is ClaimState.Open
            ? Some(textures.Released(_held.Keys, kept: [], spared: [], dropped: joined ? Owned : []))
            : None;

    private IEnumerable<IMTLResource> Owned => _made.Values.Concat(_transient.Select(static rented => rented.Resource));
}

public sealed class TexturePool(IMTLDevice device) : IDisposable {
    internal const int MaximumExtent = 16_384;
    private const long SpareReleases = 1L << 4;
    private const MTLTextureUsage Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget;

    private readonly Lock _gate = new();
    private readonly Dictionary<TextureKey, CacheEntry> _entries = [];
    private readonly List<(SpareShape Shape, IMTLResource Resource, long Use)> _spares = [];
    private readonly long _budget = (long)device.RecommendedMaxWorkingSetSize;
    private long _uses;
    private bool _disposed;

    // --- [CACHE]

    internal Option<IMTLTexture> Held(TextureKey key) {
        lock (_gate)
            return _entries.TryGetValue(key, out CacheEntry? entry) && !_disposed ? Acquired(key, entry) : None;
    }

    internal Option<T> Spare<T>(SpareShape shape) where T : class, IMTLResource {
        lock (_gate)
            return _spares.FindLastIndex(spare => spare.Shape == shape) switch { < 0 => None, var at => Optional(Taken(at) as T) };
    }

    private IMTLResource Taken(int at) {
        IMTLResource resource = _spares[at].Resource;
        _spares.RemoveAt(at);
        resource.SetPurgeableState(MTLPurgeableState.NonVolatile);
        return resource;
    }

    internal Unit Released(
        IEnumerable<TextureKey> held, IEnumerable<KeyValuePair<TextureKey, IMTLTexture>> kept, IEnumerable<(SpareShape Shape, IMTLResource Resource)> spared, IEnumerable<IMTLResource> dropped) {
        lock (_gate) {
            long use = ++_uses;
            ILookup<bool, KeyValuePair<TextureKey, IMTLTexture>> fresh = kept.ToLookup(made => !_disposed && !_entries.ContainsKey(made.Key));
            held.AsIterable().Map(key => (Key: key, Entry: _entries[key])).Iter(entry => Settled(entry.Key, entry.Entry with { Holds = entry.Entry.Holds - 1, Use = use }));
            dropped.Concat(fresh[false].Select(static made => made.Value)).AsIterable().Iter(Emptied);
            spared.AsIterable().Iter(rented => {
                rented.Resource.SetPurgeableState(MTLPurgeableState.Volatile);
                _spares.Add((rented.Shape, rented.Resource, use));
            });
            ignore(Shed(_disposed ? long.MaxValue : use - SpareReleases));
            System.Collections.Generic.HashSet<(Type Kind, UInt128 Digest)> replaced = fresh[true].Select(static made => (made.Key.Kind, made.Key.Digest)).ToHashSet();
            Evicted(Idle(use).Where(stale => replaced.Contains((stale.Key.Kind, stale.Key.Digest))));
            fresh[true].AsIterable().Iter(made => Settled(made.Key, new CacheEntry(made.Value, 0, use)));
            return (_disposed, (long)device.CurrentAllocatedSize - _budget) switch {
                (true, _) or (_, <= 0L) => unit,
                (false, var excess) => Evicted(toSeq(Idle(use).OrderBy(static idle => idle.Value.Use))
                    .FoldWhile(
                        (Excess: excess - Shed(use), Idle: Seq<KeyValuePair<TextureKey, CacheEntry>>()),
                        static (trimmed, idle) => (trimmed.Excess - (long)idle.Value.Texture.AllocatedSize, trimmed.Idle.Add(idle)), static step => step.State.Excess > 0L).Idle),
            };
        }
    }

    private Option<IMTLTexture> Acquired(TextureKey key, CacheEntry entry)
        => entry.Holds > 0 || entry.Texture.SetPurgeableState(MTLPurgeableState.NonVolatile) is not MTLPurgeableState.Empty
            ? Some((_entries[key] = entry with { Holds = entry.Holds + 1 }).Texture)
            : Purged(key, entry);

    private Option<IMTLTexture> Purged(TextureKey key, CacheEntry entry) {
        Evicted([new(key, entry)]);
        return None;
    }

    private void Settled(TextureKey key, CacheEntry entry) {
        _entries[key] = entry;
        ignore((entry.Holds, _disposed) switch {
            (0, true) => Evicted([new(key, entry)]),
            (0, false) => ignore(entry.Texture.SetPurgeableState(MTLPurgeableState.Volatile)),
            _ => unit,
        });
    }

    private IEnumerable<KeyValuePair<TextureKey, CacheEntry>> Idle(long use) => _entries.Where(entry => entry.Value.Holds is 0 && entry.Value.Use < use);

    private Unit Evicted(IEnumerable<KeyValuePair<TextureKey, CacheEntry>> stale)
        => toSeq(stale).Strict().Iter(entry => {
            _entries.Remove(entry.Key);
            Emptied(entry.Value.Texture);
        });

    private long Shed(long before) {
        Seq<IMTLResource> stale = toSeq(_spares).Filter(spare => spare.Use < before).Map(static spare => spare.Resource).Strict();
        long freed = stale.Sum(static resource => (long)resource.AllocatedSize);
        _spares.RemoveAll(spare => spare.Use < before);
        stale.Iter(Emptied);
        return freed;
    }

    private static void Emptied(IMTLResource resource) {
        resource.SetPurgeableState(MTLPurgeableState.Empty);
        resource.Dispose();
    }

    public void Dispose() {
        lock (_gate) {
            _disposed = true;
            Evicted(Idle(long.MaxValue));
            ignore(Shed(long.MaxValue));
        }
    }

    // --- [ALLOCATION]

    internal static Fin<PixelExtent> Folded(int count)
        => Fault.Unless(count <= (long)MaximumExtent * MaximumExtent, MetalReason.Oversize, count)
            .Bind(_ => PixelExtent.Validated(int.Min(count, MaximumExtent), (int)((count + (long)MaximumExtent - 1) / MaximumExtent)));

    internal static Fin<PixelExtent> Bounded(PixelExtent extent)
        => Fault.Unless(extent.Width <= MaximumExtent && extent.Height <= MaximumExtent, MetalReason.Oversize, (extent.Width, extent.Height)).Map(_ => extent);

    internal static MPSTemporaryImage Temporary(MPSCommandBuffer buffer, PixelExtent extent, int readers, int channels) {
        using MPSImageDescriptor descriptor = MPSImageDescriptor.GetImageDescriptor(MPSImageFeatureChannelFormat.Float32, (nuint)extent.Width, (nuint)extent.Height, (nuint)channels, 1, Usage);
        MPSTemporaryImage image = MPSTemporaryImage.GetTemporaryImage(buffer, descriptor);
        image.ReadCount = (nuint)readers;
        return image;
    }

    internal Fin<IMTLTexture> Persistent(PixelExtent extent, int channels) => Created(extent, MTLStorageMode.Private, channels / 4);

    public Fin<TextureLease> Leased(TextureShape shape) => Leased(shape, MTLStorageMode.Private);

    public Fin<TextureLease> Leased(PixelFrame frame)
        => Leased(new TextureShape(frame.Extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead), MTLStorageMode.Shared).Bind(lease => Written(lease.Texture, frame).Map(_ => lease).MapFail(error => {
            lease.Dispose();
            return error;
        }));

    private Fin<TextureLease> Leased(TextureShape shape, MTLStorageMode storage)
        => Bounded(shape.Extent).Bind(extent => {
            using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(shape.Format, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
            descriptor.Usage = shape.Usage;
            descriptor.StorageMode = storage;
            return Spare<IMTLTexture>(SpareShape.Of(descriptor)).Match(Some: Fin.Succ, None: () => Allocated(descriptor)).Map(texture => new TextureLease(texture, shape, Returned));
        });

    private Unit Returned(IMTLTexture texture) => Released([], [], spared: [(SpareShape.Of(texture), texture)], dropped: []);

    internal Fin<IMTLBuffer> Private(nuint length) => Optional(device.CreateBuffer(length, MTLResourceOptions.StorageModePrivate)).ToFin(Fault.Of(MetalReason.Refused, length));

    private Fin<IMTLTexture> Created(PixelExtent extent, MTLStorageMode storage, int layers)
        => Bounded(extent).Bind(bounded => {
            using MTLTextureDescriptor descriptor = Described(bounded, layers, storage);
            return Allocated(descriptor);
        });

    internal static MTLTextureDescriptor Described(PixelExtent extent, int layers, MTLStorageMode storage)
        => new() {
            TextureType = layers switch { > 1 => MTLTextureType.k2DArray, _ => MTLTextureType.k2D }, PixelFormat = MTLPixelFormat.RGBA32Float,
            Width = (nuint)extent.Width, Height = (nuint)extent.Height, ArrayLength = (nuint)layers, Usage = Usage, StorageMode = storage,
        };

    internal Fin<IMTLTexture> Allocated(MTLTextureDescriptor descriptor)
        => Optional(device.CreateTexture(descriptor)).ToFin(Fault.Of(MetalReason.Refused, (descriptor.Width, descriptor.Height, descriptor.ArrayLength, descriptor.PixelFormat)));

    // --- [UPLOADS]

    internal Fin<IMTLTexture> Uploaded(PixelFrame frame) => Created(frame.Extent, MTLStorageMode.Shared, 1).Bind(texture => Written(texture, frame));

    public static Fin<IMTLTexture> Written(IMTLTexture texture, PixelFrame frame)
        => Fault.Unless(
                texture is { StorageMode: not MTLStorageMode.Private, PixelFormat: MTLPixelFormat.RGBA32Float } && texture.Width == (nuint)frame.Extent.Width && texture.Height == (nuint)frame.Extent.Height,
                MetalReason.Mismatch, (texture.StorageMode, texture.PixelFormat, texture.Width, texture.Height, frame.Extent))
            .Map(_ => frame.Origin == Point.Empty && frame.Size == frame.Extent && !Straight(frame.Content)
                ? Replaced(texture, MemoryMarshal.Cast<float, Vector4>(frame.Block), frame.Extent)
                : Canvassed(texture, frame));

    private static IMTLTexture Canvassed(IMTLTexture texture, PixelFrame frame) {
        using MemoryOwner<Vector4> canvas = MemoryOwner<Vector4>.Allocate(frame.Extent.Width * frame.Extent.Height);
        frame.CopyTo(canvas.Memory, AlphaConvention.Associated);
        return Replaced(texture, canvas.Span, frame.Extent);
    }

    private static bool Straight(PixelContent content) => content is PixelContent.Colors colors && colors.Alpha == AlphaConvention.Straight;

    internal Fin<IMTLTexture> Uploaded(TextureBinding.Texels table) => PixelTable.Validated(table.Values, table.Width).Bind(Uploaded);

    internal Fin<IMTLTexture> Uploaded(PixelTable table)
        => PixelExtent.Validated(table.Width, table.Texels.Length / table.Width)
            .Bind(extent => Created(extent, MTLStorageMode.Shared, 1).Map(texture => Replaced(texture, table.Texels.AsSpan(), extent)));

    internal Fin<IMTLTexture> Uploaded(Lut3D table) => Uploaded(table, static lattice => lattice.Data);

    internal Fin<IMTLTexture> Uploaded(Lut1D table) => Uploaded(table, static curve => curve.Data);

    private Fin<IMTLTexture> Uploaded<T>(T table, Func<T, ReadOnlySpan<float>> colors)
        => Folded(colors(table).Length / 3).Bind(extent => Created(extent, MTLStorageMode.Shared, 1).Map(texture => {
            using SpanOwner<Vector4> texels = SpanOwner<Vector4>.Allocate(extent.Width * extent.Height, AllocationMode.Clear);
            ReadOnlySpan2D<float> rows = colors(table).AsSpan2D(colors(table).Length / 3, 3);
            rows.CopyTo(MemoryMarshal.Cast<Vector4, float>(texels.Span[..rows.Height]).AsSpan2D(rows.Height, 4)[.., ..3]);
            return Replaced(texture, texels.Span, extent);
        }));

    private static IMTLTexture Replaced(IMTLTexture texture, ReadOnlySpan<Vector4> texels, PixelExtent extent) {
        fixed (Vector4* start = texels)
            texture.ReplaceRegion(MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0, (nint)start, (nuint)(extent.Width * sizeof(Vector4)));
        return texture;
    }

    // --- [DIGESTS]

    public static UInt128 Digest(PixelFrame frame)
        => Memoized(frame, static held => new XxHash128()
            .Integer(held.Origin.X).Integer(held.Origin.Y).Integer(held.Size.Width).Integer(held.Size.Height).Integer(held.Extent.Width).Integer(held.Extent.Height).Flag(Straight(held.Content))
            .Bytes(MemoryMarshal.AsBytes(held.Block)));

    internal static UInt128 Digest(ImageSource.File file, FileInfo stamp)
        => file.Layer.Fold(new XxHash128().Text(file.Path).Flag(file.Layer.IsSome), static (digest, layer) => digest.Text(layer)).Integer(file.Content.Map(Straight).Match(Some: static straight => straight ? 2 : 1, None: static () => 0))
            .Flag(stamp.Exists).Integer(stamp.LastWriteTimeUtc.Ticks).Integer(stamp.Exists ? stamp.Length : 0L).GetCurrentHashAsUInt128();

    internal static UInt128 Digest(TextureBinding.Texels table)
        => Memoized(table, static held => new XxHash128().Integer(held.Width).Bytes(MemoryMarshal.AsBytes(held.Values.AsSpan())));

    internal static UInt128 Digest(PixelTable table) => Memoized(table, static held => new XxHash128().Integer(held.Width).Bytes(MemoryMarshal.AsBytes(held.Texels.AsSpan())));

    internal static UInt128 Digest(Lut3D table)
        => Memoized(table, static held => new XxHash128().Integer(held.Size).Floats(held.DomainMinimum).Floats(held.DomainMaximum).Bytes(MemoryMarshal.AsBytes(held.Data)));

    internal static UInt128 Digest(Lut1D table)
        => Memoized(table, static held => new XxHash128().Integer(held.Length).Flag(held.HalfDomain).Floats(held.DomainMinimum).Floats(held.DomainMaximum).Bytes(MemoryMarshal.AsBytes(held.Data)));

    private static readonly ConditionalWeakTable<object, StrongBox<UInt128>> s_memo = [];

    private static UInt128 Memoized<T>(T value, Func<T, XxHash128> fields) where T : class
        => s_memo.GetOrAdd(value, static (held, fields) => new StrongBox<UInt128>(fields((T)held).GetCurrentHashAsUInt128()), fields).Value;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Canonical {
    extension(XxHash128 digest) {
        internal XxHash128 Integer<T>(T value) where T : unmanaged, IBinaryInteger<T> {
            digest.Append(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value)));
            return digest;
        }

        internal XxHash128 Flag(bool value) => digest.Integer(value ? 1 : 0);

        internal XxHash128 Bytes(ReadOnlySpan<byte> value) {
            digest.Integer(value.Length).Append(value);
            return digest;
        }

        internal XxHash128 Floats(Vector3 value) => digest.Bytes(MemoryMarshal.AsBytes(new ReadOnlySpan<Vector3>(in value)));

        internal XxHash128 Text(ReadOnlySpan<char> value) => digest.Bytes(MemoryMarshal.AsBytes(value));
    }
}
