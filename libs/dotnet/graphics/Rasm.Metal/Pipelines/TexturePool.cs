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
    private HashMap<TextureKey, IMTLTexture> _held = [];
    private HashMap<TextureKey, IMTLTexture> _made = [];
    private LeaseState _state;

    // --- [TEXTURES]

    internal Option<IMTLTexture> Found(TextureKey key) => _made.Find(key) || _held.Find(key) || Taken(key);

    internal IMTLTexture Made(TextureKey key, IMTLTexture texture) {
        _made = _made.AddOrUpdate(key, texture);
        return texture;
    }

    private Option<IMTLTexture> Taken(TextureKey key) =>
        textures.Held(key).Map(texture => {
            _held = _held.AddOrUpdate(key, texture);
            return texture;
        });

    // --- [LIFECYCLE]

    internal Unit Began() => ignore(Interlocked.CompareExchange(ref _state, LeaseState.Committed, LeaseState.Open));

    internal Unit Completed(bool succeeded) =>
        Interlocked.Exchange(ref _state, LeaseState.Released) is LeaseState.Released ? unit : textures.Released(toSeq(_held.Keys), _made, succeeded);

    internal bool Dropped(bool joined) {
        bool open = Interlocked.CompareExchange(ref _state, LeaseState.Released, LeaseState.Open) is LeaseState.Open;
        if (open)
            ignore(textures.Released(toSeq(_held.Keys), joined ? _made : [], succeeded: false));
        return open;
    }
}

internal sealed class TexturePool(IMTLDevice device) : IDisposable {
    internal const int MaximumExtent = 16_384;
    private const MTLTextureUsage Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget;

    private readonly Lock _gate = new();
    private readonly Dictionary<TextureKey, CacheEntry> _entries = [];
    private long _uses;
    private bool _disposed;

    // --- [CACHE]

    internal Option<IMTLTexture> Held(TextureKey key) {
        lock (_gate) {
            if (_disposed || !_entries.TryGetValue(key, out CacheEntry? entry))
                return None;
            if (entry.Holds is 0 && entry.Texture.SetPurgeableState(MTLPurgeableState.NonVolatile) is MTLPurgeableState.Empty) {
                Evicted(key, entry);
                return None;
            }
            _entries[key] = entry with { Holds = entry.Holds + 1 };
            return Some(entry.Texture);
        }
    }

    internal Unit Released(Seq<TextureKey> held, HashMap<TextureKey, IMTLTexture> made, bool succeeded) {
        lock (_gate) {
            long use = ++_uses;
            foreach (TextureKey key in held) {
                if (!_entries.TryGetValue(key, out CacheEntry? entry))
                    continue;
                CacheEntry updated = entry with { Holds = int.Max(entry.Holds - 1, 0), Use = use };
                switch ((_disposed, updated.Holds)) {
                    case (true, 0):
                        Evicted(key, updated);
                        break;
                    case (true, _):
                        _entries[key] = updated;
                        break;
                    default:
                        Idled(key, updated);
                        break;
                }
            }
            foreach ((TextureKey key, IMTLTexture texture) in made.AsIterable()) {
                if (_disposed || !succeeded || _entries.ContainsKey(key)) {
                    Emptied(texture);
                    continue;
                }
                foreach ((TextureKey stale, CacheEntry entry) in _entries.Where(entry => entry.Value.Holds is 0 && entry.Value.Use < use && key.Replaces(entry.Key)).ToArray())
                    Evicted(stale, entry);
                Idled(key, new CacheEntry(texture, 0, use));
            }
            if (!_disposed)
                Trimmed(use);
        }
        return unit;
    }

    private void Idled(TextureKey key, CacheEntry entry) {
        if (entry.Holds is 0)
            _ = entry.Texture.SetPurgeableState(MTLPurgeableState.Volatile);
        _entries[key] = entry;
    }

    private void Trimmed(long use) {
        long excess = (long)device.CurrentAllocatedSize - (long)device.RecommendedMaxWorkingSetSize;
        if (excess <= 0L)
            return;
        foreach ((TextureKey key, CacheEntry entry) in _entries.Where(entry => entry.Value.Holds is 0 && entry.Value.Use < use).OrderBy(static entry => entry.Value.Use).ToArray()) {
            Evicted(key, entry);
            excess -= (long)entry.Texture.AllocatedSize;
            if (excess <= 0L)
                return;
        }
    }

    private void Evicted(TextureKey key, CacheEntry entry) {
        _entries.Remove(key);
        Emptied(entry.Texture);
    }

    private static void Emptied(IMTLTexture texture) {
        _ = texture.SetPurgeableState(MTLPurgeableState.Empty);
        texture.Dispose();
    }

    public void Dispose() {
        lock (_gate) {
            _disposed = true;
            foreach ((TextureKey key, CacheEntry entry) in _entries.Where(static entry => entry.Value.Holds <= 0).ToArray())
                Evicted(key, entry);
        }
    }

    // --- [ALLOCATION]

    internal static Fin<PixelExtent> Folded(int count) => PixelExtent.Validated(int.Min(count, MaximumExtent), (count + MaximumExtent - 1) / MaximumExtent);

    internal static Fin<PixelExtent> Bounded(PixelExtent extent) =>
        Fault.Unless(extent.Width <= MaximumExtent && extent.Height <= MaximumExtent, MetalReason.Oversize, (extent.Width, extent.Height)).Map(_ => extent);

    internal static MPSTemporaryImage Temporary(MPSCommandBuffer buffer, PixelExtent extent, int readers, int channels) {
        using MPSImageDescriptor descriptor = MPSImageDescriptor.GetImageDescriptor(MPSImageFeatureChannelFormat.Float32, (nuint)extent.Width, (nuint)extent.Height, (nuint)channels, 1, Usage);
        MPSTemporaryImage image = MPSTemporaryImage.GetTemporaryImage(buffer, descriptor);
        image.ReadCount = (nuint)readers;
        return image;
    }

    internal Fin<IMTLTexture> Persistent(PixelExtent extent, int channels) => Created(extent.Width, extent.Height, MTLStorageMode.Private, channels / 4);

    private Fin<IMTLTexture> Created(int width, int height, MTLStorageMode storage, int layers) =>
        PixelExtent.Validated(width, height).Bind(Bounded).Bind(extent => {
            using MTLTextureDescriptor descriptor = new() {
                TextureType = layers > 1 ? MTLTextureType.k2DArray : MTLTextureType.k2D, PixelFormat = MTLPixelFormat.RGBA32Float, Width = (nuint)extent.Width, Height = (nuint)extent.Height,
                ArrayLength = (nuint)layers, Usage = Usage, StorageMode = storage,
            };
            return Optional(device.CreateTexture(descriptor)).ToFin(Fault.Of(MetalReason.Refused, (width, height, layers)));
        });

    // --- [UPLOADS]

    internal Fin<IMTLTexture> Uploaded(PixelFrame frame) =>
        frame.Origin == Point.Empty && frame.Size == frame.Extent
            ? Written(MemoryMarshal.Cast<float, Vector4>(frame.Block), frame.Extent.Width, frame.Extent.Height)
            : Bounded(frame.Extent).Bind(extent => {
                using SpanOwner<Vector4> canvas = SpanOwner<Vector4>.Allocate(extent.Width * extent.Height, AllocationMode.Clear);
                Rectangle visible = Rectangle.Intersect(frame.Window, new Rectangle(0, 0, extent.Width, extent.Height));
                if (!visible.IsEmpty)
                    frame.View.Span.Slice(visible.Top - frame.Origin.Y, visible.Left - frame.Origin.X, visible.Height, visible.Width)
                        .CopyTo(canvas.Span.AsSpan2D(extent.Height, extent.Width).Slice(visible.Top, visible.Left, visible.Height, visible.Width));
                return Written(canvas.Span, extent.Width, extent.Height);
            });

    internal Fin<IMTLTexture> Uploaded(TextureBinding.Texels table) => UploadedTable(table.Values.AsSpan(), table.Width);

    internal Fin<IMTLTexture> Uploaded(PixelTable table) => UploadedTable(table.Texels.AsSpan(), table.Width);

    private Fin<IMTLTexture> UploadedTable(ReadOnlySpan<Vector4> texels, int width) =>
        width > 0 && texels.Length > 0 && texels.Length % width is 0
            ? Written(texels, width, texels.Length / width)
            : Fault.Of(Rasm.Imaging.ImagingReason.Miscounted, (width, texels.Length));

    internal Fin<IMTLTexture> Uploaded(TextureBinding.Lattice table) =>
        (table.Values.Size * table.Values.Size * table.Values.Size) switch {
            var nodes => Folded(nodes).Bind(extent => {
                using SpanOwner<Vector4> lattice = SpanOwner<Vector4>.Allocate(extent.Width * extent.Height, AllocationMode.Clear);
                Span2D<float> channels = MemoryMarshal.Cast<Vector4, float>(lattice.Span[..nodes]).AsSpan2D(nodes, 4);
                table.Values.Data.AsSpan2D(nodes, 3).CopyTo(channels[.., ..3]);
                channels.GetColumn(3).Fill(1f);
                return Written(lattice.Span, extent.Width, extent.Height);
            }),
        };

    internal Fin<IMTLTexture> Uploaded(TextureBinding.Curve table) =>
        Folded(table.Values.Length).Bind(extent => {
            using SpanOwner<Vector4> curve = SpanOwner<Vector4>.Allocate(extent.Width * extent.Height, AllocationMode.Clear);
            Span2D<float> channels = MemoryMarshal.Cast<Vector4, float>(curve.Span[..table.Values.Length]).AsSpan2D(table.Values.Length, 4);
            table.Values.Data.AsSpan2D(table.Values.Length, 3).CopyTo(channels[.., ..3]);
            return Written(curve.Span, extent.Width, extent.Height);
        });

    private Fin<IMTLTexture> Written(ReadOnlySpan<Vector4> texels, int width, int height) {
        Fin<IMTLTexture> created = Created(width, height, MTLStorageMode.Shared, 1);
        if (created is Fin<IMTLTexture>.Succ { Value: var texture }) {
            fixed (Vector4* start = texels)
                texture.ReplaceRegion(MTLRegion.Create2D(0, 0, width, height), 0, (nint)start, (nuint)(width * sizeof(Vector4)));
        }
        return created;
    }

    // --- [DIGESTS]

    internal static UInt128 Digest(PixelFrame frame) =>
        Memoized(frame, static frame => Hashed(static (digest, held) =>
            toSeq(Range(0, held.Size.Height)).Fold(
                digest.Integer(held.Origin.X).Integer(held.Origin.Y).Integer(held.Size.Width).Integer(held.Size.Height).Integer(held.Extent.Width).Integer(held.Extent.Height),
                (rows, row) => rows.Bytes(MemoryMarshal.AsBytes(held.View.Span.GetRowSpan(row)))), frame));

    internal static UInt128 Digest(ImageSource.File file, FileInfo stamp) =>
        Hashed(static (digest, held) => held.File.Layer.Fold(digest.Text(held.File.Path).Flag(held.File.Layer.IsSome), static (named, layer) => named.Text(layer)) switch {
            var named when held.Stamp.Exists => named.Integer(held.Stamp.LastWriteTimeUtc.Ticks).Integer(held.Stamp.Length),
            var named => named,
        }, (File: file, Stamp: stamp));

    internal static UInt128 Digest(TextureBinding.Texels table) => Hashed(static (digest, table) => digest.Integer(table.Width).Bytes(MemoryMarshal.AsBytes(table.Values.AsSpan())), table);

    internal static UInt128 Digest(PixelTable table) => Hashed(static (digest, table) => digest.Integer(table.Width).Bytes(MemoryMarshal.AsBytes(table.Texels.AsSpan())), table);

    internal static UInt128 Digest(TextureBinding.Lattice table) =>
        Memoized(table.Values, static values => Hashed(static (digest, held) => digest.Integer(held.Size).Floats(held.DomainMinimum).Floats(held.DomainMaximum).Bytes(MemoryMarshal.AsBytes(held.Data)), values));

    internal static UInt128 Digest(TextureBinding.Curve table) =>
        Memoized(table.Values, static values => Hashed(static (digest, held) => digest.Integer(held.Length).Flag(held.HalfDomain).Floats(held.DomainMinimum).Floats(held.DomainMaximum)
            .Bytes(MemoryMarshal.AsBytes(held.Data)), values));

    private static readonly ConditionalWeakTable<object, StrongBox<UInt128>> s_memo = [];

    private static UInt128 Memoized<T>(T value, Func<T, UInt128> digest) where T : class => s_memo.GetValue(value, held => new StrongBox<UInt128>(digest((T)held))).Value;

    private static UInt128 Hashed<T>(Func<XxHash128, T, XxHash128> fields, T value) => fields(new XxHash128(), value).GetCurrentHashAsUInt128();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Canonical {
    extension(XxHash128 digest) {
        internal XxHash128 Integer<T>(T value) where T : unmanaged, IBinaryInteger<T> {
            Span<byte> field = stackalloc byte[value.GetByteCount()];
            _ = value.WriteLittleEndian(field);
            digest.Append(field);
            return digest;
        }

        internal XxHash128 Flag(bool value) => digest.Integer(value ? 1 : 0);

        internal XxHash128 Bytes(ReadOnlySpan<byte> value) {
            digest.Integer(value.Length).Append(value);
            return digest;
        }

        internal XxHash128 Floats(Vector3 value) => digest.Bytes(MemoryMarshal.AsBytes(new ReadOnlySpan<Vector3>(in value)));

        internal XxHash128 Text(ReadOnlySpan<char> value) {
            using SpanOwner<byte> bytes = SpanOwner<byte>.Allocate(System.Text.Encoding.UTF8.GetByteCount(value));
            _ = System.Text.Encoding.UTF8.GetBytes(value, bytes.Span);
            return digest.Bytes(bytes.Span);
        }
    }
}
