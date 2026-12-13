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
    private Option<IMTLTexture> _transient;
    private LeaseState _state;

    // --- [TEXTURES]

    internal Option<IMTLTexture> Found(TextureKey key)
        => _made.Find(key) || _held.Find(key) || textures.Held(key).Do(texture => _held = _held.AddOrUpdate(key, texture));

    internal IMTLTexture Made(Option<TextureKey> key, IMTLTexture texture) {
        key.Match(
            Some: id => _made = _made.AddOrUpdate(id, texture),
            None: () => _transient = Some(texture));
        return texture;
    }

    // --- [LIFECYCLE]

    internal Unit Began() => ignore(Interlocked.CompareExchange(ref _state, LeaseState.Committed, LeaseState.Open));

    internal Unit Completed(bool succeeded)
        => (Interlocked.Exchange(ref _state, LeaseState.Released), succeeded) switch {
            (LeaseState.Released, _) => unit,
            (_, true) => textures.Released(toSeq(_held.Keys), kept: _made, dropped: _transient.ToSeq()),
            (_, false) => textures.Released(toSeq(_held.Keys), kept: [], dropped: _transient.ToSeq() + toSeq(_made.Values)),
        };

    internal bool Dropped(bool joined)
        => Some(Interlocked.CompareExchange(ref _state, LeaseState.Released, LeaseState.Open)).Filter(static prior => prior is LeaseState.Open)
            .Do(_ => textures.Released(toSeq(_held.Keys), kept: [], dropped: joined ? _transient.ToSeq() + toSeq(_made.Values) : [])).IsSome;
}

internal sealed class TexturePool(IMTLDevice device) : IDisposable {
    internal const int MaximumExtent = 16_384;
    private const MTLTextureUsage Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget;

    private readonly Lock _gate = new();
    private HashMap<TextureKey, CacheEntry> _entries = [];
    private long _uses;
    private bool _disposed;

    // --- [CACHE]

    internal Option<IMTLTexture> Held(TextureKey key) {
        lock (_gate)
            return _entries.Find(key).Filter(_ => !_disposed).Bind(entry => Settled(key, entry with { Holds = entry.Holds + 1 }));
    }

    internal Unit Released(Seq<TextureKey> held, HashMap<TextureKey, IMTLTexture> kept, Seq<IMTLTexture> dropped) {
        lock (_gate) {
            long use = ++_uses;
            held.Iter(key => _entries.Find(key).Iter(entry => Settled(key, entry with { Holds = entry.Holds - 1, Use = use })));
            dropped.Iter(Emptied);
            kept.Iter((key, texture) => _entries.Find(key).Match(
                Some: _ => Emptied(texture),
                None: () => {
                    _entries.AsIterable().Filter(stale => stale.Value.Holds is 0 && stale.Value.Use < use && key.Replaces(stale.Key)).Iter(stale => Evicted(stale.Key, stale.Value));
                    Settled(key, new CacheEntry(texture, 0, use));
                }));
            return _disposed ? unit : Trimmed(use);
        }
    }

    private Option<IMTLTexture> Settled(TextureKey key, CacheEntry entry) {
        MTLPurgeableState prior = entry.Texture.SetPurgeableState(entry.Holds is 0 ? MTLPurgeableState.Volatile : MTLPurgeableState.NonVolatile);
        Option<CacheEntry> kept = Some(entry).Filter(held => prior is not MTLPurgeableState.Empty && (held.Holds > 0 || !_disposed));
        kept.Match(Some: held => _entries = _entries.AddOrUpdate(key, held), None: () => Evicted(key, entry));
        return kept.Map(static held => held.Texture);
    }

    private Unit Trimmed(long use)
        => ((long)device.CurrentAllocatedSize - (long)device.RecommendedMaxWorkingSetSize) switch {
            <= 0L => unit,
            var excess => toSeq(_entries.AsIterable().Filter(idle => idle.Value.Holds is 0 && idle.Value.Use < use).OrderBy(static idle => idle.Value.Use))
                .FoldWhile((Excess: excess, Idle: Seq<(TextureKey Key, CacheEntry Value)>()), static (trimmed, idle) => (trimmed.Excess - (long)idle.Value.Texture.AllocatedSize, trimmed.Idle.Add(idle)), static step => step.State.Excess > 0L)
                .Idle.Iter(idle => Evicted(idle.Key, idle.Value)),
        };

    private void Evicted(TextureKey key, CacheEntry entry) {
        _entries = _entries.Remove(key);
        Emptied(entry.Texture);
    }

    private static void Emptied(IMTLTexture texture) {
        texture.SetPurgeableState(MTLPurgeableState.Empty);
        texture.Dispose();
    }

    public void Dispose() {
        lock (_gate) {
            _disposed = true;
            _entries.AsIterable().Filter(static idle => idle.Value.Holds is 0).Iter(idle => Evicted(idle.Key, idle.Value));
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

    private Fin<IMTLTexture> Created(PixelExtent extent, MTLStorageMode storage, int layers)
        => Bounded(extent).Bind(bounded => {
            using MTLTextureDescriptor descriptor = new() {
                TextureType = layers switch { > 1 => MTLTextureType.k2DArray, _ => MTLTextureType.k2D }, PixelFormat = MTLPixelFormat.RGBA32Float,
                Width = (nuint)bounded.Width, Height = (nuint)bounded.Height, ArrayLength = (nuint)layers, Usage = Usage, StorageMode = storage,
            };
            return Optional(device.CreateTexture(descriptor)).ToFin(Fault.Of(MetalReason.Refused, (bounded.Width, bounded.Height, layers)));
        });

    // --- [UPLOADS]

    internal Fin<IMTLTexture> Uploaded(PixelFrame frame)
        => frame.Origin == Point.Empty && frame.Size == frame.Extent
            ? Written(MemoryMarshal.Cast<float, Vector4>(frame.Block), frame.Extent)
            : Bounded(frame.Extent).Bind(extent => {
                using SpanOwner<Vector4> canvas = SpanOwner<Vector4>.Allocate(extent.Width * extent.Height, AllocationMode.Clear);
                Rectangle visible = Rectangle.Intersect(frame.Window, new Rectangle(0, 0, extent.Width, extent.Height));
                if (visible is { Width: > 0, Height: > 0 })
                    frame.View.Span.Slice(visible.Top - frame.Origin.Y, visible.Left - frame.Origin.X, visible.Height, visible.Width)
                        .CopyTo(canvas.Span.AsSpan2D(extent.Height, extent.Width).Slice(visible.Top, visible.Left, visible.Height, visible.Width));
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
        Fin<IMTLTexture> created = Created(extent, MTLStorageMode.Shared, 1);
        fixed (Vector4* start = texels) {
            nint pixels = (nint)start;
            created.IfSucc(texture => texture.ReplaceRegion(MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0, pixels, (nuint)(extent.Width * sizeof(Vector4))));
        }

        return created;
    }

    // --- [DIGESTS]

    internal static UInt128 Digest(PixelFrame frame)
        => Memoized(frame, static held => Range(0, held.Size.Height).Fold(
            new XxHash128().Integer(held.Origin.X).Integer(held.Origin.Y).Integer(held.Size.Width).Integer(held.Size.Height).Integer(held.Extent.Width).Integer(held.Extent.Height),
            (digest, row) => digest.Bytes(MemoryMarshal.AsBytes(held.View.Span.GetRowSpan(row)))));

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
