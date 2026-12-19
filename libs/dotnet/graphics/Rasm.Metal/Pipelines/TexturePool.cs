using System.Collections.Generic;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using TinyEXR;

namespace Rasm.Metal.Pipelines;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct TextureKey(Type Kind, UInt128 Digest, UInt128 Content = default) {
    internal static TextureKey Pass(UInt128 digest) => new(typeof(Node), digest);
}

internal sealed record CachedTexture(IMTLTexture Texture, Seq<TextureKey> Ancestors, HashMap<UInt128, UInt128> Stamps, int Holds = 0, long Use = 0);

internal readonly record struct SpareShape(
    nuint Length, MTLPixelFormat Format = default, MTLTextureType Type = default, MTLTextureUsage Usage = default, MTLResourceOptions Options = default,
    nuint Width = 0, nuint Height = 0, nuint Depth = 0, nuint Levels = 0, nuint Samples = 0, nuint RowBytes = 0,
    MTLTextureSwizzleChannels Swizzle = default, MTLTextureCompressionType Compression = default, bool Optimized = false, MTLSparsePageSize PageSize = default) {
    internal static SpareShape Of(MTLTextureDescriptor texture, nuint rowBytes = 0)
        => new(texture.ArrayLength, texture.PixelFormat, texture.TextureType, texture.Usage, texture.ResourceOptions, texture.Width, texture.Height, texture.Depth,
            texture.MipmapLevelCount, texture.SampleCount, rowBytes, texture.Swizzle, texture.CompressionType, texture.AllowGpuOptimizedContents, texture.PlacementSparsePageSize);

    internal IMTLResource StorageOf(IMTLResource resource) => RowBytes != 0 && resource is IMTLTexture { Buffer: { } buffer } ? buffer : resource;
}

internal enum ClaimState {
    Open = 0,
    Committed = 1,
    Released = 2,
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PoolClaim(TexturePool textures) {
    private readonly Dictionary<TextureKey, IMTLTexture> _held = [];
    private readonly Dictionary<TextureKey, CachedTexture> _made = [];
    private readonly List<(SpareShape Shape, IMTLResource Resource)> _transient = [];
    private HashMap<UInt128, UInt128> _observed;
    private LanguageExt.HashSet<NativeHandle> _lent;
    private ClaimState _state;

    // --- [TEXTURES]

    internal Unit Observe(HashMap<UInt128, UInt128> stamps) {
        _observed += stamps;
        return unit;
    }

    internal Unit Lent(Seq<IMTLTexture> textures) => ignore(_lent = _lent.TryAddRange(textures.Map(static texture => texture.Handle)));

    internal Option<IMTLTexture> Found(TextureKey key)
        => Optional(_made.GetValueOrDefault(key)).Map(static made => made.Texture)
            || Optional(_held.GetValueOrDefault(key)) || textures.Held(key).Map(texture => _held[key] = texture);

    internal IMTLTexture Made(TextureKey key, IMTLTexture texture, Seq<TextureKey> ancestors = default, HashMap<UInt128, UInt128> stamps = default)
        => (_made[key] = new CachedTexture(texture, ancestors, stamps)).Texture;

    internal Fin<IMTLTexture> Texture(PixelExtent extent, int channels)
        => TexturePool.WithImage(extent, channels / 4, MTLStorageMode.Private, Texture);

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
        => Interlocked.Exchange(ref _state, ClaimState.Released) is ClaimState.Released ? unit : Released(succeeded, joined: true);

    internal Option<Unit> Dropped(bool joined)
        => Interlocked.CompareExchange(ref _state, ClaimState.Released, ClaimState.Open) is ClaimState.Open
            ? Some(Released(published: false, joined))
            : None;

    private Unit Released(bool published, bool joined)
        => textures.Released(_held.Keys, published ? _made : [], published ? _transient : [],
            published || !joined ? [] : _made.Values.Select(static made => made.Texture).Concat(_transient.Select(static rented => rented.Resource)),
            published ? _observed : default, _lent);
}

public sealed class TexturePool(IMTLDevice device, Option<long> budget = default) : IDisposable {
    internal const int MaximumExtent = 16_384;
    private const long SpareReleases = 1L << 4;
    private const MTLTextureUsage Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget;

    private readonly record struct IdleResource(SpareShape Shape, IMTLResource Resource, IMTLResource Storage, long Bytes, long Use);

    private readonly Lock _gate = new();
    private readonly Dictionary<TextureKey, CachedTexture> _entries = [];
    private readonly List<IdleResource> _spares = [];
    private LanguageExt.HashSet<NativeHandle> _lent;
    private long _uses;
    private bool _disposed;

    public long Budget { get; } = budget.Match(Some: static limit => long.Max(limit, 0L), None: () => (long)device.RecommendedMaxWorkingSetSize);

    // --- [CACHE]

    internal Option<IMTLTexture> Held(TextureKey key) {
        lock (_gate) {
            Option<CachedTexture> found = !_disposed ? Optional(_entries.GetValueOrDefault(key)) : None;
            Option<CachedTexture> alive = found.Filter(held => held.Holds > 0
                || Purgeability(held.Texture, held.Texture, MTLPurgeableState.NonVolatile) is not MTLPurgeableState.Empty);
            found.Filter(_ => alive.IsNone).Iter(purged => Evicted([new(key, purged)]));
            return alive.Map(held => (_entries[key] = held with { Holds = held.Holds + 1 }).Texture);
        }
    }

    internal Option<T> Spare<T>(SpareShape shape) where T : class, IMTLResource {
        lock (_gate)
            return _spares.FindLastIndex(spare => spare.Shape == shape && spare.Resource is T) switch {
                < 0 => None,
                var index => Taken<T>(index),
            };
    }

    private T Taken<T>(int index) where T : class, IMTLResource {
        IdleResource spare = _spares[index];
        _spares.RemoveAt(index);
        _ = Purgeability(spare.Resource, spare.Storage, MTLPurgeableState.NonVolatile);
        return (T)spare.Resource;
    }

    internal Unit Released(
        IEnumerable<TextureKey> held, IEnumerable<KeyValuePair<TextureKey, CachedTexture>> kept, IEnumerable<(SpareShape Shape, IMTLResource Resource)> spared,
        IEnumerable<IMTLResource> dropped, HashMap<UInt128, UInt128> observed, LanguageExt.HashSet<NativeHandle> lent = default) {
        lock (_gate) {
            long use = ++_uses;
            ILookup<bool, KeyValuePair<TextureKey, CachedTexture>> fresh = kept.ToLookup(made => !_disposed && !_entries.ContainsKey(made.Key));
            Seq<(TextureKey Key, CachedTexture Entry)> released = toSeq(held).Map(key => (Key: key, Entry: _entries[key])).Strict();
            _lent = _lent.TryAddRange(released.Map(static entry => entry.Entry.Texture.Handle).Concat(kept.Select(static made => made.Value.Texture.Handle))
                .Concat(spared.Select(static rented => rented.Resource.Handle)).Concat(dropped.Select(static resource => resource.Handle)).Where(lent.Contains));
            released.Iter(entry => Settled(entry.Key, entry.Entry with { Holds = entry.Entry.Holds - 1, Use = use }));
            (released.Bind(static entry => entry.Entry.Ancestors) + toSeq(fresh[true]).Bind(static made => made.Value.Ancestors)).Distinct()
                .Iter(ancestor => Optional(_entries.GetValueOrDefault(ancestor)).Iter(entry => _entries[ancestor] = entry with { Use = use }));
            dropped.Concat(fresh[false].Select(static made => made.Value.Texture)).AsIterable().Iter(resource => Discarded(resource));
            _spares.AddRange(spared.Select(rented => Idle(rented.Shape, rented.Resource, use)));
            LanguageExt.HashSet<(Type Kind, UInt128 Digest)> replaced = toHashSet(fresh[true].Select(static made => (made.Key.Kind, made.Key.Digest)));
            Seq<KeyValuePair<TextureKey, CachedTexture>> changed = toSeq(_entries.Where(entry => entry.Value.Holds is 0
                && (replaced.Contains((entry.Key.Kind, entry.Key.Digest))
                    || entry.Value.Stamps.Exists((input, stamp) => observed.Find(input).Exists(current => current != stamp))))).Strict();
            LanguageExt.HashSet<TextureKey> staleKeys = toHashSet(changed.Map(static entry => entry.Key));
            Seq<KeyValuePair<TextureKey, CachedTexture>> cascaded = staleKeys.IsEmpty
                ? changed
                : changed + toSeq(_entries.Where(entry => entry.Value.Holds is 0 && !staleKeys.Contains(entry.Key) && entry.Value.Ancestors.Exists(staleKeys.Contains)));
            Evicted(cascaded);
            fresh[true].AsIterable().Iter(made => Settled(made.Key, made.Value with { Use = use }));
            return Trimmed(use);
        }
    }

    private IdleResource Idle(SpareShape shape, IMTLResource resource, long use) {
        IMTLResource storage = shape.StorageOf(resource);
        _ = Purgeability(resource, storage, MTLPurgeableState.Volatile);
        return new IdleResource(shape, resource, storage, (long)storage.AllocatedSize, use);
    }

    private Unit Trimmed(long use) {
        Shed(_disposed ? long.MaxValue : use - SpareReleases);
        long resident = _entries.Values.Sum(static entry => (long)entry.Texture.AllocatedSize) + _spares.Sum(static spare => spare.Bytes);
        long excess = long.Max(resident - Budget, (long)device.CurrentAllocatedSize - (long)device.RecommendedMaxWorkingSetSize);
        return (_disposed, excess) switch {
            (true, _) or (_, <= 0L) => unit,
            (false, _) => Evicted(toSeq(_entries.Where(static entry => entry.Value.Holds is 0)
                .OrderBy(static idle => idle.Value.Use).ThenByDescending(static idle => idle.Value.Ancestors.Count))
                .FoldWhile(
                    (Excess: excess - ShedExcess(excess), Idle: Seq<KeyValuePair<TextureKey, CachedTexture>>()),
                    static (trimmed, idle) => (trimmed.Excess - (long)idle.Value.Texture.AllocatedSize, trimmed.Idle.Add(idle)),
                    static step => step.State.Excess > 0L).Idle),
        };
    }

    private void Settled(TextureKey key, CachedTexture entry) {
        _entries[key] = entry;
        ignore((entry.Holds, _disposed) switch {
            (0, true) => Evicted([new(key, entry)]),
            (0, false) => ignore(Purgeability(entry.Texture, entry.Texture, MTLPurgeableState.Volatile)),
            _ => unit,
        });
    }

    private Unit Evicted(IEnumerable<KeyValuePair<TextureKey, CachedTexture>> stale)
        => toSeq(stale).Strict().Iter(entry => {
            _entries.Remove(entry.Key);
            _ = Discarded(entry.Value.Texture);
        });

    private void Shed(long before) => ShedPrefix(_spares.FindIndex(spare => spare.Use >= before) is >= 0 and var firstKept ? firstKept : _spares.Count);

    private long ShedExcess(long excess) {
        (long remaining, int count) = toSeq(_spares).FoldWhile(
            (Remaining: excess, Count: 0),
            static (state, spare) => (state.Remaining - spare.Bytes, state.Count + 1),
            static step => step.State.Remaining > 0L);
        ShedPrefix(count);
        return excess - remaining;
    }

    private void ShedPrefix(int count) {
        _spares.Take(count).AsIterable().Iter(spare => Discarded(spare.Resource, spare.Storage));
        _spares.RemoveRange(0, count);
    }

    private Unit Discarded(IMTLResource resource, IMTLResource? backing = null, bool empty = true) {
        IMTLResource storage = backing ?? resource;
        _ = Purgeability(resource, storage, empty ? MTLPurgeableState.Empty : MTLPurgeableState.KeepCurrent);
        _lent = _lent.Remove(resource.Handle);
        Optional(ReferenceEquals(resource, storage) ? null : storage).Iter(static held => held.Dispose());
        resource.Dispose();
        return unit;
    }

    private MTLPurgeableState Purgeability(IMTLResource resource, IMTLResource storage, MTLPurgeableState state)
        => state is MTLPurgeableState.KeepCurrent || _lent.Contains(resource.Handle) ? MTLPurgeableState.KeepCurrent : storage.SetPurgeableState(state);

    public void Dispose() {
        lock (_gate) {
            _disposed = true;
            Evicted(_entries.Where(static entry => entry.Value.Holds is 0));
            Shed(long.MaxValue);
        }
    }

    // --- [ALLOCATION]

    internal static Fin<PixelExtent> Folded(int count)
        => Fault.Unless(count <= (long)MaximumExtent * MaximumExtent, MetalReason.Oversize, count)
            .Bind(_ => PixelExtent.Validated(int.Min(count, MaximumExtent), (int)((count + (long)MaximumExtent - 1) / MaximumExtent)));

    internal static Fin<PixelExtent> Bounded(PixelExtent extent)
        => Fault.Unless(extent.Width <= MaximumExtent && extent.Height <= MaximumExtent, MetalReason.Oversize, (extent.Width, extent.Height)).Map(_ => extent);

    internal static MPSTemporaryImage Temporary(MPSCommandBuffer buffer, PixelExtent extent, int readers, int channels) {
        using MPSImageDescriptor descriptor = MPSImageDescriptor.GetImageDescriptor(
            MPSImageFeatureChannelFormat.Float32, (nuint)extent.Width, (nuint)extent.Height, (nuint)channels, 1, Usage);
        MPSTemporaryImage image = MPSTemporaryImage.GetTemporaryImage(buffer, descriptor);
        image.ReadCount = (nuint)readers;
        return image;
    }

    internal Fin<IMTLTexture> Persistent(PixelExtent extent, int channels)
        => WithImage(extent, channels / 4, MTLStorageMode.Private, descriptor =>
            Spare<IMTLTexture>(SpareShape.Of(descriptor)).Match(Some: Fin.Succ, None: () => Allocated(descriptor)));

    public Fin<TextureLease> Leased(TextureShape shape) => Leased(shape, MTLStorageMode.Private);

    public Fin<TextureLease> Leased(PixelFrame frame) => Leased(frame, None);

    public Fin<TextureLease> Leased(PixelFrame frame, ColorEncoding straightEncoding) => Leased(frame, Some(straightEncoding));

    private Fin<TextureLease> Leased(PixelFrame frame, Option<ColorEncoding> straightEncoding)
        => Leased(new TextureShape(frame.Extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead), MTLStorageMode.Shared)
            .Bind(lease => Written(lease.Texture, frame, straightEncoding).Map(_ => lease).MapFail(error => {
                lease.Dispose();
                return error;
            }));

    /// <summary>Copies encoded texels into a shared 2D color texture.</summary>
    /// <remarks>The span starts at the lowest address. A negative stride puts the first image row at the end of the span's strided rows.</remarks>
    public Fin<TextureLease> Leased(TextureShape shape, ReadOnlySpan<byte> bytes, int bytesPerRow) {
        unsafe {
            fixed (byte* start = bytes)
                return Leased(shape, (nint)start, bytes.Length, bytesPerRow);
        }
    }

    private Fin<TextureLease> Leased(TextureShape shape, nint start, int length, int bytesPerRow)
        => from extent in Bounded(shape.Extent)
           let texel = TexelBytes(shape.Format)
           from known in Fault.Unless(texel > 0, ImagingReason.Unsupported, shape.Format)
           let width = extent.Width * texel
           let stride = extent.Height is 1 ? width : bytesPerRow
           from fits in Fault.Unless(long.Abs(stride) >= width && (extent.Height - 1L) * long.Abs(stride) + width <= length, ImagingReason.Range,
               (length, bytesPerRow, shape.Extent, shape.Format))
           from lease in LeasedLinear(shape, width)
           from filled in Filled(lease, start + (stride < 0 ? (nint)((extent.Height - 1L) * -stride) : 0), stride, width, extent.Height)
           select filled;

    public Fin<TextureLease> Mapped(TextureShape shape)
        => TexelBytes(shape.Format) switch {
            0 => Fault.Of(ImagingReason.Unsupported, shape.Format),
            var texel => Bounded(shape.Extent).Bind(extent => LeasedLinear(shape, extent.Width * texel)),
        };

    private Fin<TextureLease> LeasedLinear(TextureShape shape, int rowBytes) {
        nuint alignment = device.GetMinimumLinearTextureAlignment(shape.Format);
        nuint stride = alignment > 0 ? ((nuint)rowBytes + alignment - 1) / alignment * alignment : 0;
        nuint length = stride * (nuint)shape.Extent.Height;
        return Fault.Unless(stride > 0 && length <= device.MaxBufferLength && length <= int.MaxValue, MetalReason.Oversize, (shape, length))
            .Bind(_ => Leased(shape, MTLStorageMode.Shared, stride));
    }

    private static Fin<TextureLease> Filled(TextureLease lease, nint first, int stride, int width, int height)
        => lease.Texture switch {
            { Buffer.Contents: not 0 and var address } texture => Copied(lease, new RowCopy(first, stride, address + (nint)texture.BufferOffset, (int)texture.BufferBytesPerRow, width), height),
            _ => Refused(lease),
        };

    private static Fin<TextureLease> Copied(TextureLease lease, RowCopy rows, int height) {
        ParallelHelper.For(0, height, in rows);
        return lease;
    }

    private static Fin<TextureLease> Refused(TextureLease lease) {
        lease.Dispose();
        return Fault.Of(MetalReason.Refused, lease.Shape);
    }

    private readonly unsafe struct RowCopy(nint source, int stride, nint target, int pitch, int width) : IAction {
        public void Invoke(int i) => new ReadOnlySpan<byte>((byte*)source + (nint)i * stride, width).CopyTo(new Span<byte>((byte*)target + (nint)i * pitch, width));
    }

    private static int TexelBytes(MTLPixelFormat format) => format switch {
        MTLPixelFormat.A8Unorm or MTLPixelFormat.R8Unorm or MTLPixelFormat.R8Unorm_sRGB or MTLPixelFormat.R8Snorm or MTLPixelFormat.R8Uint or MTLPixelFormat.R8Sint => 1,
        MTLPixelFormat.RG8Unorm or MTLPixelFormat.RG8Unorm_sRGB or MTLPixelFormat.RG8Snorm or MTLPixelFormat.RG8Uint or MTLPixelFormat.RG8Sint
            or MTLPixelFormat.R16Unorm or MTLPixelFormat.R16Snorm or MTLPixelFormat.R16Uint or MTLPixelFormat.R16Sint or MTLPixelFormat.R16Float
            or MTLPixelFormat.B5G6R5Unorm or MTLPixelFormat.A1BGR5Unorm or MTLPixelFormat.ABGR4Unorm or MTLPixelFormat.BGR5A1Unorm => 2,
        MTLPixelFormat.BGRA8Unorm or MTLPixelFormat.BGRA8Unorm_sRGB
            or MTLPixelFormat.RGBA8Unorm or MTLPixelFormat.RGBA8Unorm_sRGB or MTLPixelFormat.RGBA8Snorm or MTLPixelFormat.RGBA8Uint or MTLPixelFormat.RGBA8Sint
            or MTLPixelFormat.RG16Unorm or MTLPixelFormat.RG16Snorm or MTLPixelFormat.RG16Uint or MTLPixelFormat.RG16Sint or MTLPixelFormat.RG16Float
            or MTLPixelFormat.R32Uint or MTLPixelFormat.R32Sint or MTLPixelFormat.R32Float
            or MTLPixelFormat.RGB10A2Unorm or MTLPixelFormat.RGB10A2Uint or MTLPixelFormat.BGR10A2Unorm or MTLPixelFormat.RG11B10Float or MTLPixelFormat.RGB9E5Float
            or MTLPixelFormat.BGR10_XR or MTLPixelFormat.BGR10_XR_sRGB => 4,
        MTLPixelFormat.RGBA16Unorm or MTLPixelFormat.RGBA16Snorm or MTLPixelFormat.RGBA16Uint or MTLPixelFormat.RGBA16Sint or MTLPixelFormat.RGBA16Float
            or MTLPixelFormat.RG32Uint or MTLPixelFormat.RG32Sint or MTLPixelFormat.RG32Float
            or MTLPixelFormat.BGRA10_XR or MTLPixelFormat.BGRA10_XR_sRGB => 8,
        MTLPixelFormat.RGBA32Uint or MTLPixelFormat.RGBA32Sint or MTLPixelFormat.RGBA32Float => 16,
        _ => 0,
    };

    internal Fin<TextureLease> Leased(TextureShape shape, MTLStorageMode storage, nuint stride = 0)

        => Bounded(shape.Extent).Bind(extent => {
            using MTLTextureDescriptor descriptor = new() {
                TextureType = MTLTextureType.k2D, PixelFormat = shape.Format, Width = (nuint)extent.Width, Height = (nuint)extent.Height, StorageMode = storage, Usage = shape.Usage,
            };
            SpareShape allocation = SpareShape.Of(descriptor, stride);
            lock (_gate)
                return _disposed ? Error.New(new ObjectDisposedException(nameof(TexturePool))) : Spare<IMTLTexture>(allocation)
                    .Match(Some: Fin.Succ, None: () => stride == 0 ? Allocated(descriptor) : Linear(descriptor, stride))
                    .Map(texture => new TextureLease(texture, shape, (returned, reusable) => Returned(allocation, returned, reusable)));
        });

    private Fin<IMTLTexture> Linear(MTLTextureDescriptor descriptor, nuint stride) {
        using IMTLBuffer? storage = device.CreateBuffer(stride * descriptor.Height, MTLResourceOptions.StorageModeShared);
        return Optional(storage?.CreateTexture(descriptor, 0, stride)).ToFin(Fault.Of(MetalReason.Refused, (descriptor.Width, descriptor.Height, descriptor.PixelFormat, stride)));
    }

    private Unit Returned(SpareShape shape, IMTLTexture texture, bool reusable) {
        lock (_gate)
            return reusable && !_disposed ? ReturnedSpare(shape, texture) : Discarded(texture, shape.StorageOf(texture), empty: reusable);
    }

    private Unit ReturnedSpare(SpareShape shape, IMTLTexture texture) {
        long use = ++_uses;
        _spares.Add(Idle(shape, texture, use));
        return Trimmed(use);
    }

    internal Fin<IMTLBuffer> Private(nuint length) => Optional(device.CreateBuffer(length, MTLResourceOptions.StorageModePrivate)).ToFin(Fault.Of(MetalReason.Refused, length));

    internal static Fin<IMTLTexture> WithImage(PixelExtent extent, int layers, MTLStorageMode storage, Func<MTLTextureDescriptor, Fin<IMTLTexture>> allocate)
        => Bounded(extent).Bind(bounded => {
            using MTLTextureDescriptor descriptor = new() {
                TextureType = layers > 1 ? MTLTextureType.k2DArray : MTLTextureType.k2D, PixelFormat = MTLPixelFormat.RGBA32Float,
                Width = (nuint)bounded.Width, Height = (nuint)bounded.Height, ArrayLength = (nuint)layers, Usage = Usage, StorageMode = storage,
            };
            return allocate(descriptor);
        });

    internal Fin<IMTLTexture> Allocated(MTLTextureDescriptor descriptor)
        => Optional(device.CreateTexture(descriptor)).ToFin(Fault.Of(MetalReason.Refused, (descriptor.Width, descriptor.Height, descriptor.ArrayLength, descriptor.PixelFormat)));

    // --- [UPLOADS]

    private Fin<IMTLTexture> UploadTarget(PixelExtent extent) => WithImage(extent, 1, MTLStorageMode.Shared, Allocated);

    internal Fin<IMTLTexture> Uploaded(PixelFrame frame)
        => UploadTarget(frame.Extent).Bind(texture => Written(texture, frame).MapFail(error => {
            texture.Dispose();
            return error;
        }));

    public static Fin<IMTLTexture> Written(IMTLTexture texture, PixelFrame frame) => Written(texture, frame, None);

    private static Fin<IMTLTexture> Written(IMTLTexture texture, PixelFrame frame, Option<ColorEncoding> straightEncoding)
        => Fault.Unless(
                texture is { StorageMode: MTLStorageMode.Shared or MTLStorageMode.Managed, PixelFormat: MTLPixelFormat.RGBA32Float, TextureType: MTLTextureType.k2D }
                    && texture.Width == (nuint)frame.Extent.Width && texture.Height == (nuint)frame.Extent.Height,
                MetalReason.Mismatch, (texture.StorageMode, texture.PixelFormat, texture.Width, texture.Height, frame.Extent))
            .Bind(Fin<IMTLTexture> (_) => frame.Origin == Point.Empty && frame.Size == frame.Extent && straightEncoding.Match(
                    Some: encoding => Straight(frame.Content) && frame.Content.Encoding == Some(encoding),
                    None: () => !Straight(frame.Content))
                ? Fin.Succ(Replaced(texture, MemoryMarshal.Cast<float, Vector4>(frame.Block), frame.Extent))
                : Canvassed(texture, frame, straightEncoding));

    private static Fin<IMTLTexture> Canvassed(IMTLTexture texture, PixelFrame frame, Option<ColorEncoding> straightEncoding) {
        using MemoryOwner<Vector4> canvas = MemoryOwner<Vector4>.Allocate(frame.Extent.Width * frame.Extent.Height);
        return straightEncoding.Match(Some: encoding => frame.CopyStraightTo(canvas.Memory, encoding), None: () => {
            frame.CopyTo(canvas.Memory, AlphaConvention.Associated);
            return unit;
        }).Map(_ => Replaced(texture, canvas.Span, frame.Extent));
    }

    private static bool Straight(PixelContent content) => content is PixelContent.Colors colors && colors.Alpha == AlphaConvention.Straight;

    internal Fin<IMTLTexture> Uploaded(PixelTable table)
        => PixelExtent.Validated(table.Width, table.Texels.Length / table.Width)
            .Bind(extent => UploadTarget(extent).Map(texture => Replaced(texture, table.Texels.AsSpan(), extent)));

    internal Fin<IMTLTexture> Uploaded(Lut3D table) => Uploaded(table, static lattice => lattice.Data);

    internal Fin<IMTLTexture> Uploaded(Lut1D table) => Uploaded(table, static curve => curve.Data);

    private Fin<IMTLTexture> Uploaded<T>(T table, Func<T, ReadOnlySpan<float>> colors)
        => Folded(colors(table).Length / 3).Bind(extent => UploadTarget(extent).Map(texture => {
            using SpanOwner<Vector4> texels = SpanOwner<Vector4>.Allocate(extent.Width * extent.Height, AllocationMode.Clear);
            ReadOnlySpan<float> data = colors(table);
            ReadOnlySpan2D<float> rows = data.AsSpan2D(data.Length / 3, 3);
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
            .Integer(held.Origin.X).Integer(held.Origin.Y).Integer(held.Size.Width).Integer(held.Size.Height)
            .Integer(held.Extent.Width).Integer(held.Extent.Height).Flag(Straight(held.Content))
            .Bytes(MemoryMarshal.AsBytes(held.Block)));

    internal static UInt128 PathDigest(ImageSource.File file) => FileKey(file).GetCurrentHashAsUInt128();

    internal static UInt128 Digest(ImageSource.File file, FileInfo stamp)
        => FileKey(file).Flag(stamp.Exists).Integer(stamp.LastWriteTimeUtc.Ticks).Integer(stamp.Exists ? stamp.Length : 0L).GetCurrentHashAsUInt128();

    private static XxHash128 FileKey(ImageSource.File file)
        => file.Layer.Fold(new XxHash128().Text(file.Path).Flag(file.Layer.IsSome), static (digest, layer) => digest.Text(layer))
            .Integer(file.Content.Map(Straight).Match(Some: static straight => straight ? 2 : 1, None: static () => 0));

    internal static UInt128 Digest(PixelTable table) => Memoized(table, static held => new XxHash128().Integer(held.Width).Bytes(MemoryMarshal.AsBytes(held.Texels.AsSpan())));

    internal static UInt128 Digest(Lut3D table)
        => Memoized(table, static held => new XxHash128().Integer(held.Size)
            .Vector(held.DomainMinimum).Vector(held.DomainMaximum).Bytes(MemoryMarshal.AsBytes(held.Data)));

    internal static UInt128 Digest(Lut1D table)
        => Memoized(table, static held => new XxHash128().Integer(held.Length).Flag(held.HalfDomain)
            .Vector(held.DomainMinimum).Vector(held.DomainMaximum).Bytes(MemoryMarshal.AsBytes(held.Data)));

    private static readonly ConditionalWeakTable<object, StrongBox<UInt128>> s_memo = [];

    private static UInt128 Memoized<T>(T value, Func<T, XxHash128> fields) where T : class
        => s_memo.GetOrAdd(value, static (held, fields) => new StrongBox<UInt128>(fields((T)held).GetCurrentHashAsUInt128()), fields).Value;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MetalTextures {
    extension(IMTLTexture texture) {
        internal bool Supports(IMTLDevice device, MTLTextureUsage required, MTLTextureType type = MTLTextureType.k2D)
            => texture.Device.Handle == device.Handle && texture.TextureType == type && !texture.FramebufferOnly
            && texture.StorageMode is MTLStorageMode.Shared or MTLStorageMode.Managed or MTLStorageMode.Private
            && (texture.Usage is MTLTextureUsage.Unknown || texture.Usage.HasFlag(required));

        private IMTLTexture Allocation => texture.ParentTexture?.Allocation ?? texture;

        internal bool SharesStorage(IMTLTexture other) {
            IMTLTexture read = texture.Allocation;
            IMTLTexture write = other.Allocation;
            IMTLBuffer? readBuffer = read.Buffer;
            IMTLBuffer? writeBuffer = write.Buffer;
            return read.Handle == write.Handle
                || (readBuffer is { } buffer && writeBuffer?.Handle == buffer.Handle
                    ? read is not { TextureType: MTLTextureType.k2D, BufferBytesPerRow: > 0 }
                        || write is not { TextureType: MTLTextureType.k2D, BufferBytesPerRow: > 0 }
                        || Overlaps(read.BufferOffset, read.BufferBytesPerRow * read.Height, write.BufferOffset, write.BufferBytesPerRow * write.Height)
                    : HeapOverlaps((IMTLResource?)readBuffer ?? read, (IMTLResource?)writeBuffer ?? write))
                || (read.IOSurface is { } surface && write.IOSurface?.SurfaceId == surface.SurfaceId && read.IOSurfacePlane == write.IOSurfacePlane);
        }
    }

    private static bool HeapOverlaps(IMTLResource read, IMTLResource write)
        => read.Heap is { } heap && write.Heap?.Handle == heap.Handle
            && (heap.Type is MTLHeapType.Placement
                ? Overlaps(read.HeapOffset, read.AllocatedSize, write.HeapOffset, write.AllocatedSize)
                : read.IsAliasable || write.IsAliasable);

    private static bool Overlaps(nuint first, nuint firstLength, nuint second, nuint secondLength)
        => firstLength is 0 || secondLength is 0 || (first <= second ? second - first < firstLength : first - second < secondLength);

    extension(MPSImage image) {
        internal IO<PixelExtent> Colored
            => IO.lift(Fault.Unless(image.PixelFormat is MTLPixelFormat.RGBA32Float, ImagingReason.Unsupported, image.PixelFormat)
                .Bind(_ => PixelExtent.Validated((int)image.Width, (int)image.Height)));
    }

    extension(MPSTemporaryImage image) {
        internal Unit Free() => image.ReadCount > 0 ? ignore(image.ReadCount = 0) : unit;
    }
}
