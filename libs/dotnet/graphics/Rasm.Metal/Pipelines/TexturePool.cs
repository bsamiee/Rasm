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
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Pipelines;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct TextureKey(Type Kind, UInt128 Digest, UInt128 Content = default) {
    internal static TextureKey Pass(UInt128 digest) => new(typeof(Node), digest);

    internal bool Replaces(TextureKey stale) => Kind == stale.Kind && (Digest == stale.Digest || (Content != default && Content == stale.Content));
}

internal sealed record CacheEntry(IMTLTexture Texture, int Holds, long Use);

internal enum LeaseState {
    Open = 0,
    Committed = 1,
    Released = 2,
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class TextureLease(TexturePool textures) {
    private readonly Dictionary<TextureKey, IMTLTexture> _held = [];
    private readonly Dictionary<TextureKey, IMTLTexture> _made = [];
    private readonly List<IMTLResource> _transient = [];
    private LeaseState _state;

    // --- [TEXTURES]

    internal Option<IMTLTexture> Found(TextureKey key)
        => _made.TryGetValue(key, out IMTLTexture? found) || _held.TryGetValue(key, out found) ? Some(found) : textures.Held(key).Map(texture => _held[key] = texture);

    internal IMTLTexture Made(Option<TextureKey> key, IMTLTexture texture) {
        key.Match(
            Some: id => _made[id] = texture,
            None: () => _transient.Add(texture));
        return texture;
    }

    internal Fin<IMTLTexture> Texture(PixelExtent extent, int channels)
        => TexturePool.Bounded(extent).Bind(bounded => {
            using MTLTextureDescriptor descriptor = TexturePool.Described(bounded, channels / 4);
            return Texture(descriptor);
        });

    internal Fin<IMTLTexture> Texture(MTLTextureDescriptor descriptor)
        => Rented(
            spare => spare.PixelFormat == descriptor.PixelFormat && spare.TextureType == descriptor.TextureType && spare.Usage == descriptor.Usage
                && spare.Width == descriptor.Width && spare.Height == descriptor.Height && spare.ArrayLength == descriptor.ArrayLength,
            () => textures.Allocated(descriptor));

    internal Fin<IMTLBuffer> Buffer(nuint length) => Rented(spare => spare.Length == length, () => textures.Private(length));

    private Fin<T> Rented<T>(Func<T, bool> fits, Func<Fin<T>> made) where T : class, IMTLResource
        => textures.Spare(fits).Match(Some: Fin.Succ, None: made).Map(resource => {
            _transient.Add(resource);
            return resource;
        });

    // --- [LIFECYCLE]

    internal Unit Began() => ignore(Interlocked.CompareExchange(ref _state, LeaseState.Committed, LeaseState.Open));

    internal Unit Completed(bool succeeded)
        => (Interlocked.Exchange(ref _state, LeaseState.Released), succeeded) switch {
            (LeaseState.Released, _) => unit,
            (_, true) => textures.Released(_held.Keys, kept: _made, spared: _transient, dropped: []),
            (_, false) => textures.Released(_held.Keys, kept: [], spared: [], dropped: _made.Values.Concat(_transient)),
        };

    internal bool Dropped(bool joined)
        => Some(Interlocked.CompareExchange(ref _state, LeaseState.Released, LeaseState.Open)).Filter(static prior => prior is LeaseState.Open)
            .Do(_ => textures.Released(_held.Keys, kept: [], spared: [], dropped: joined ? _made.Values.Concat(_transient) : [])).IsSome;
}

internal sealed class TexturePool(IMTLDevice device) : IDisposable {
    internal const int MaximumExtent = 16_384;
    private const long SpareReleases = 1L << 4;
    private const MTLTextureUsage Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget;

    private readonly Lock _gate = new();
    private readonly Dictionary<TextureKey, CacheEntry> _entries = [];
    private readonly List<(IMTLResource Resource, long Use)> _spares = [];
    private readonly long _budget = (long)device.RecommendedMaxWorkingSetSize;
    private long _uses;
    private bool _disposed;

    // --- [CACHE]

    internal Option<IMTLTexture> Held(TextureKey key) {
        lock (_gate)
            return _entries.TryGetValue(key, out CacheEntry? entry) && !_disposed ? Acquired(key, entry) : None;
    }

    internal Option<T> Spare<T>(Func<T, bool> fits) where T : class, IMTLResource {
        lock (_gate)
            return toSeq(_spares).Choose(spare => spare.Resource is T resource && fits(resource) ? Some((Spare: spare, Resource: resource)) : None).Head.Map(found => {
                _spares.Remove(found.Spare);
                found.Resource.SetPurgeableState(MTLPurgeableState.NonVolatile);
                return found.Resource;
            });
    }

    internal Unit Released(
        IEnumerable<TextureKey> held, IEnumerable<KeyValuePair<TextureKey, IMTLTexture>> kept, IEnumerable<IMTLResource> spared, IEnumerable<IMTLResource> dropped) {
        lock (_gate) {
            long use = ++_uses;
            ILookup<bool, KeyValuePair<TextureKey, IMTLTexture>> fresh = kept.ToLookup(made => !_disposed && !_entries.ContainsKey(made.Key));
            held.AsIterable().Map(key => (Key: key, Entry: _entries[key])).Iter(entry => Settled(entry.Key, entry.Entry with { Holds = entry.Entry.Holds - 1, Use = use }));
            dropped.Concat(fresh[false].Select(static made => made.Value)).AsIterable().Iter(Emptied);
            spared.AsIterable().Iter(resource => {
                resource.SetPurgeableState(MTLPurgeableState.Volatile);
                _spares.Add((resource, use));
            });
            ignore(Shed(_disposed ? long.MaxValue : use - SpareReleases));
            Evicted(Idle(use).Where(stale => fresh[true].Any(made => made.Key.Replaces(stale.Key))));
            fresh[true].AsIterable().Iter(made => Settled(made.Key, new CacheEntry(made.Value, 0, use)));
            return _disposed ? unit : Trimmed(use);
        }
    }

    private Option<IMTLTexture> Acquired(TextureKey key, CacheEntry entry) {
        Option<CacheEntry> live = Some(entry with { Holds = entry.Holds + 1 })
            .Filter(held => held.Holds > 1 || held.Texture.SetPurgeableState(MTLPurgeableState.NonVolatile) is not MTLPurgeableState.Empty);
        live.Match(Some: held => _entries[key] = held, None: () => Evicted([new(key, entry)]));
        return live.Map(static held => held.Texture);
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

    private Unit Trimmed(long use)
        => ((long)device.CurrentAllocatedSize - _budget) switch {
            <= 0L => unit,
            long excess => Evicted(toSeq(Idle(use).OrderBy(static idle => idle.Value.Use))
                .FoldWhile(
                    (Excess: excess - Shed(use), Idle: Seq<KeyValuePair<TextureKey, CacheEntry>>()),
                    static (trimmed, idle) => (trimmed.Excess - (long)idle.Value.Texture.AllocatedSize, trimmed.Idle.Add(idle)), static step => step.State.Excess > 0L).Idle),
        };

    private Unit Evicted(IEnumerable<KeyValuePair<TextureKey, CacheEntry>> stale)
        => toSeq(stale).Strict().Iter(entry => {
            _entries.Remove(entry.Key);
            Emptied(entry.Value.Texture);
        });

    private long Shed(long before) {
        Seq<IMTLResource> stale = toSeq(_spares).Filter(spare => spare.Use < before).Map(static spare => spare.Resource).Strict();
        long freed = stale.Fold(0L, static (sum, resource) => sum + (long)resource.AllocatedSize);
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

    internal Fin<IMTLBuffer> Private(nuint length)
        => Optional(device.CreateBuffer(length, MTLResourceOptions.StorageModePrivate)).ToFin(Fault.Of(MetalReason.Refused, length));

    private Fin<IMTLTexture> Created(PixelExtent extent, MTLStorageMode storage, int layers)
        => Bounded(extent).Bind(bounded => {
            using MTLTextureDescriptor descriptor = Described(bounded, layers);
            descriptor.StorageMode = storage;
            return Allocated(descriptor);
        });

    internal static MTLTextureDescriptor Described(PixelExtent extent, int layers)
        => new() {
            TextureType = layers switch { > 1 => MTLTextureType.k2DArray, _ => MTLTextureType.k2D }, PixelFormat = MTLPixelFormat.RGBA32Float,
            Width = (nuint)extent.Width, Height = (nuint)extent.Height, ArrayLength = (nuint)layers, Usage = Usage, StorageMode = MTLStorageMode.Private,
        };

    internal Fin<IMTLTexture> Allocated(MTLTextureDescriptor descriptor)
        => Optional(device.CreateTexture(descriptor)).ToFin(Fault.Of(MetalReason.Refused, (descriptor.Width, descriptor.Height, descriptor.ArrayLength, descriptor.PixelFormat)));

    // --- [UPLOADS]

    internal Fin<IMTLTexture> Uploaded(PixelFrame frame)
        => frame.Origin == Point.Empty && frame.Size == frame.Extent
            ? Written(MemoryMarshal.Cast<float, Vector4>(frame.Block), frame.Extent)
            : Bounded(frame.Extent).Bind(extent => {
                using SpanOwner<Vector4> canvas = SpanOwner<Vector4>.Allocate(extent.Width * extent.Height, AllocationMode.Clear);
                Rectangle visible = Rectangle.Intersect(frame.Window, new Rectangle(0, 0, extent.Width, extent.Height));
                ReadOnlySpan2D<Vector4> shown = visible.IsEmpty ? default : frame.View.Span.Slice(visible.Top - frame.Origin.Y, visible.Left - frame.Origin.X, visible.Height, visible.Width);
                shown.CopyTo(canvas.Span.AsSpan2D(extent.Height, extent.Width).Slice(visible.Top, visible.Left, visible.Height, visible.Width));
                return Written(canvas.Span, extent);
            });

    internal Fin<IMTLTexture> Uploaded(TextureBinding.Texels table) => PixelTable.Validated(table.Values, table.Width).Bind(Uploaded);

    internal Fin<IMTLTexture> Uploaded(PixelTable table)
        => PixelExtent.Validated(table.Width, table.Texels.Length / table.Width).Bind(extent => Written(table.Texels.AsSpan(), extent));

    internal Fin<IMTLTexture> Uploaded(TextureBinding.Lattice table) => Uploaded(table.Values, static lattice => lattice.Data);

    internal Fin<IMTLTexture> Uploaded(TextureBinding.Curve table) => Uploaded(table.Values, static curve => curve.Data);

    private Fin<IMTLTexture> Uploaded<T>(T table, Func<T, ReadOnlySpan<float>> colors)
        => Folded(colors(table).Length / 3).Bind(extent => {
            using SpanOwner<Vector4> texels = SpanOwner<Vector4>.Allocate(extent.Width * extent.Height, AllocationMode.Clear);
            ReadOnlySpan2D<float> rows = colors(table).AsSpan2D(colors(table).Length / 3, 3);
            rows.CopyTo(MemoryMarshal.Cast<Vector4, float>(texels.Span[..rows.Height]).AsSpan2D(rows.Height, 4)[.., ..3]);
            return Written(texels.Span, extent);
        });

    private Fin<IMTLTexture> Written(ReadOnlySpan<Vector4> texels, PixelExtent extent) {
        fixed (Vector4* start = texels) {
            nint pixels = (nint)start;
            return Created(extent, MTLStorageMode.Shared, 1).Map(texture => {
                texture.ReplaceRegion(MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0, pixels, (nuint)(extent.Width * sizeof(Vector4)));
                return texture;
            });
        }
    }

    // --- [DIGESTS]

    internal static UInt128 Digest(PixelFrame frame)
        => Memoized(frame, static held => new XxHash128()
            .Integer(held.Origin.X).Integer(held.Origin.Y).Integer(held.Size.Width).Integer(held.Size.Height).Integer(held.Extent.Width).Integer(held.Extent.Height)
            .Bytes(MemoryMarshal.AsBytes(held.Block)));

    internal static UInt128 Digest(ImageSource.File file, FileInfo stamp)
        => Some(stamp).Filter(static found => found.Exists).Fold(
            file.Layer.Fold(new XxHash128().Text(file.Path).Flag(file.Layer.IsSome), static (digest, layer) => digest.Text(layer)),
            static (digest, found) => digest.Integer(found.LastWriteTimeUtc.Ticks).Integer(found.Length)).GetCurrentHashAsUInt128();

    internal static UInt128 Digest(TextureBinding.Texels table) => new XxHash128().Integer(table.Width).Bytes(MemoryMarshal.AsBytes(table.Values.AsSpan())).GetCurrentHashAsUInt128();

    internal static UInt128 Digest(PixelTable table) => new XxHash128().Integer(table.Width).Bytes(MemoryMarshal.AsBytes(table.Texels.AsSpan())).GetCurrentHashAsUInt128();

    internal static UInt128 Digest(TextureBinding.Lattice table)
        => Memoized(table.Values, static held => new XxHash128().Integer(held.Size).Floats(held.DomainMinimum).Floats(held.DomainMaximum).Bytes(MemoryMarshal.AsBytes(held.Data)));

    internal static UInt128 Digest(TextureBinding.Curve table)
        => Memoized(table.Values, static held => new XxHash128().Integer(held.Length).Flag(held.HalfDomain).Floats(held.DomainMinimum).Floats(held.DomainMaximum).Bytes(MemoryMarshal.AsBytes(held.Data)));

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
