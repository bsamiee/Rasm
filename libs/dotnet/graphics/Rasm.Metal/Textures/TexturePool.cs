using System.Collections.Generic;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Metal.Pictures;
using TinyEXR;

namespace Rasm.Metal.Textures;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct TextureKey(Type Kind, UInt128 Digest, UInt128 Content = default) {
    internal static TextureKey Pass(UInt128 digest) => new(typeof(Node), digest);
}

internal sealed record CachedTexture(IMTLTexture Texture, Seq<TextureKey> Ancestors, HashMap<UInt128, UInt128> Stamps, int Holds = 0, long Use = 0, bool Retired = false);

internal readonly record struct SpareShape(
    nuint Length, MTLPixelFormat Format = default, MTLTextureType Type = default, MTLTextureUsage Usage = default, MTLResourceOptions Options = default,
    nuint Width = 0, nuint Height = 0, nuint Depth = 0, nuint Levels = 0, nuint Samples = 0, nuint RowBytes = 0,
    MTLTextureSwizzleChannels Swizzle = default, MTLTextureCompressionType Compression = default, bool Optimized = false, MTLSparsePageSize PageSize = default) {
    internal static SpareShape Of(MTLTextureDescriptor texture, nuint rowBytes = 0)
        => new(texture.ArrayLength, texture.PixelFormat, texture.TextureType, texture.Usage, texture.ResourceOptions, texture.Width, texture.Height, texture.Depth,
            texture.MipmapLevelCount, texture.SampleCount, rowBytes, texture.Swizzle, texture.CompressionType, texture.AllowGpuOptimizedContents, texture.PlacementSparsePageSize);

    internal IMTLResource StorageOf(IMTLResource resource) => RowBytes != 0 && resource is IMTLTexture { Buffer: { } buffer } ? buffer : resource;
}

public sealed class TexturePool(IMTLDevice device, Option<long> budget = default) : IDisposable {
    private readonly record struct IdleResource(SpareShape Shape, IMTLResource Resource, IMTLResource Storage, long Bytes, long Use);

    public const int MaximumExtent = 16_384;
    private const long SpareReleases = 1L << 4;

    private static readonly ConditionalWeakTable<object, StrongBox<UInt128>> s_memo = [];

    private readonly Lock _gate = new();
    private readonly Dictionary<TextureKey, CachedTexture> _entries = [];
    private readonly List<IdleResource> _spares = [];
    private LanguageExt.HashSet<NativeHandle> _lent;
    private long _resident;
    private long _uses;
    private bool _disposed;

    public IMTLDevice Device => device;
    public long Budget { get; } = budget.Match(Some: static limit => long.Max(limit, 0L), None: () => (long)device.RecommendedMaxWorkingSetSize);

    // --- [CACHE]

    internal Option<IMTLTexture> Held(TextureKey key) {
        lock (_gate) {
            Option<CachedTexture> found = !_disposed ? Optional(_entries.GetValueOrDefault(key)).Filter(static entry => !entry.Retired) : None;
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
        _resident -= spare.Bytes;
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
            released.Iter(entry => {
                Track(entry.Entry.Texture);
                Settled(entry.Key, entry.Entry with { Holds = entry.Entry.Holds - 1, Use = use });
            });
            (released.Bind(static entry => entry.Entry.Ancestors) + toSeq(fresh[true]).Bind(static made => made.Value.Ancestors)).Distinct()
                .Iter(ancestor => Optional(_entries.GetValueOrDefault(ancestor)).Iter(entry => _entries[ancestor] = entry with { Use = use }));
            dropped.Concat(fresh[false].Select(static made => made.Value.Texture)).AsIterable().Iter(resource => Discarded(resource));
            _spares.AddRange(spared.Select(rented => {
                Track(rented.Resource);
                return Idle(rented.Shape, rented.Resource, use);
            }));
            LanguageExt.HashSet<(Type Kind, UInt128 Digest)> replaced = toHashSet(fresh[true].Select(static made => (made.Key.Kind, made.Key.Digest)));
            LanguageExt.HashSet<TextureKey> stale = replaced.IsEmpty && observed.IsEmpty ? default : toHashSet(_entries
                .Where(entry => replaced.Contains((entry.Key.Kind, entry.Key.Digest))
                    || entry.Value.Stamps.Exists((input, stamp) => observed.Find(input).Exists(current => current != stamp)))
                .Select(static entry => entry.Key));
            ignore(stale.IsEmpty ? unit : Evicted(_entries.Where(entry => stale.Contains(entry.Key) || entry.Value.Ancestors.Exists(stale.Contains))));
            fresh[true].AsIterable().Iter(made => {
                Track(made.Value.Texture);
                _resident += (long)made.Value.Texture.AllocatedSize;
                Settled(made.Key, made.Value with { Use = use });
            });
            return Trimmed(use);
        }

        void Track(IMTLResource resource) => _lent = lent.Contains(resource.Handle) ? _lent.TryAdd(resource.Handle) : _lent;
    }

    private IdleResource Idle(SpareShape shape, IMTLResource resource, long use) {
        IMTLResource storage = shape.StorageOf(resource);
        _ = Purgeability(resource, storage, MTLPurgeableState.Volatile);
        long bytes = (long)storage.AllocatedSize;
        _resident += bytes;
        return new IdleResource(shape, resource, storage, bytes, use);
    }

    private Unit Trimmed(long use) {
        long oldest = _disposed ? long.MaxValue : use - SpareReleases;
        long excess = _disposed ? 0L : long.Max(_resident - Budget, (long)device.CurrentAllocatedSize - (long)device.RecommendedMaxWorkingSetSize);
        (long remaining, int count) = toSeq(_spares).FoldWhile(
            (Remaining: excess, Count: 0),
            static (state, spare) => (state.Remaining - spare.Bytes, state.Count + 1),
            step => step.State.Remaining > 0L || step.Value.Use < oldest);
        ShedPrefix(count);
        return remaining <= 0L ? unit : Evicted(toSeq(_entries.Where(static entry => entry.Value.Holds is 0)
                .OrderBy(static idle => idle.Value.Use).ThenByDescending(static idle => idle.Value.Ancestors.Count))
            .FoldWhile(
                (Excess: remaining, Idle: Seq<KeyValuePair<TextureKey, CachedTexture>>()),
                static (trimmed, idle) => (trimmed.Excess - (long)idle.Value.Texture.AllocatedSize, trimmed.Idle.Add(idle)),
                static step => step.State.Excess > 0L).Idle);
    }

    private void Settled(TextureKey key, CachedTexture entry) {
        _entries[key] = entry;
        ignore((entry.Holds, _disposed || entry.Retired) switch {
            (0, true) => Removed(key, entry.Texture),
            (0, false) => ignore(Purgeability(entry.Texture, entry.Texture, MTLPurgeableState.Volatile)),
            _ => unit,
        });
    }

    private Unit Evicted(IEnumerable<KeyValuePair<TextureKey, CachedTexture>> stale)
        => toSeq(stale).Strict().Iter(entry => {
            _ = entry.Value.Holds > 0 ? ignore(_entries[entry.Key] = entry.Value with { Retired = true }) : Removed(entry.Key, entry.Value.Texture);
        });

    private Unit Removed(TextureKey key, IMTLTexture texture) {
        _entries.Remove(key);
        _resident -= (long)texture.AllocatedSize;
        return Discarded(texture);
    }

    private void ShedPrefix(int count) {
        _spares.Take(count).AsIterable().Iter(spare => {
            _resident -= spare.Bytes;
            _ = Discarded(spare.Resource, spare.Storage);
        });
        _spares.RemoveRange(0, count);
    }

    private Unit Discarded(IMTLResource resource, IMTLResource? backing = null) {
        _lent = _lent.Remove(resource.Handle);
        Optional(backing).Filter(held => !ReferenceEquals(resource, held)).Iter(static held => held.Dispose());
        resource.Dispose();
        return unit;
    }

    private MTLPurgeableState Purgeability(IMTLResource resource, IMTLResource storage, MTLPurgeableState state)
        => _lent.Contains(resource.Handle) ? MTLPurgeableState.KeepCurrent : storage.SetPurgeableState(state);

    // --- [ALLOCATION]

    internal static Fin<PixelExtent> Folded(int count)
        => Fault.Unless(count <= (long)MaximumExtent * MaximumExtent, MetalReason.Oversize, count)
            .Bind(_ => PixelExtent.Validated(int.Min(count, MaximumExtent), (int)((count + (long)MaximumExtent - 1) / MaximumExtent)));

    internal static Fin<PixelExtent> Bounded(PixelExtent extent)
        => Fault.Unless(extent.Width <= MaximumExtent && extent.Height <= MaximumExtent, MetalReason.Oversize, (extent.Width, extent.Height)).Map(_ => extent);

    internal static MPSTemporaryImage Temporary(MPSCommandBuffer buffer, PixelExtent extent, int readers, int channels, MPSImageFeatureChannelFormat format) {
        using MPSImageDescriptor descriptor = Describe(extent, channels, TargetKind.Written, format);
        MPSTemporaryImage image = MPSTemporaryImage.GetTemporaryImage(buffer, descriptor);
        image.ReadCount = (nuint)readers;
        return image;
    }

    internal Fin<IMTLTexture> Persistent(PixelExtent extent, int channels, TargetKind kind)
        => WithImage(extent, channels, MTLStorageMode.Private, descriptor =>
            Spare<IMTLTexture>(SpareShape.Of(descriptor)).Match(Some: Fin.Succ, None: () => Allocated(descriptor)), kind);

    public Fin<TextureLease> Leased(TextureShape shape) => Bounded(shape.Extent).Bind(_ => Leased(shape, MTLStorageMode.Private));

    public Fin<TextureLease> Leased(PixelFrame frame) => Leased(frame, None);

    public Fin<TextureLease> Leased(PixelFrame frame, ColorEncoding straightEncoding) => Leased(frame, Some(straightEncoding));

    private Fin<TextureLease> Leased(PixelFrame frame, Option<ColorEncoding> straightEncoding)
        => Bounded(frame.Extent).Bind(extent => Leased(new TextureShape(extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead), MTLStorageMode.Shared))
            .Bind(lease => Filled(lease, target => Written(target.Texture, frame, straightEncoding)));

    public Fin<TextureLease> Leased(TextureShape shape, ReadOnlySpan<byte> bytes, int bytesPerRow) {
        fixed (byte* start = bytes)
            return Leased(shape, (nint)start, bytes.Length, bytesPerRow);
    }

    private Fin<TextureLease> Leased(TextureShape shape, nint start, int length, int bytesPerRow)
        => from layout in LinearLayout(shape)
           let extent = shape.Extent
           let width = extent.Width * layout.Texel
           let stride = extent.Height is 1 ? width : bytesPerRow
           from fits in Fault.Unless(long.Abs(stride) >= width && (extent.Height - 1L) * long.Abs(stride) + width <= length, ImagingReason.Range,
               (length, bytesPerRow, shape.Extent, shape.Format))
           from lease in Leased(shape, MTLStorageMode.Shared, layout.Stride)
           from filled in Filled(lease, target => target.Texture switch {
               var texture when stride > 0 && stride % layout.Texel is 0 => Fin.Succ(Replaced(texture, start, extent, stride)),
               { Buffer.Contents: not 0 and var address } texture => Copied(texture, address + (nint)texture.BufferOffset, start, stride, width, extent.Height),
               _ => Fault.Of(MetalReason.Refused, shape),
           })
           select filled;

    public Fin<TextureLease> Mapped(TextureShape shape)
        => LinearLayout(shape).Bind(layout => Leased(shape, MTLStorageMode.Shared, layout.Stride));

    public Fin<long> MappedBytes(TextureShape shape) => LinearLayout(shape).Map(static layout => layout.Length);

    private Fin<(int Texel, nuint Stride, long Length)> LinearLayout(TextureShape shape)
        => from extent in Bounded(shape.Extent)
           from texel in TexelBytes(shape.Format)
           let alignment = device.GetMinimumLinearTextureAlignment(shape.Format)
           let stride = alignment switch { 0 => 0U, _ => ((nuint)extent.Width * (nuint)texel + alignment - 1) / alignment * alignment }
           let length = stride * (nuint)extent.Height
           from fits in Fault.Unless(stride > 0 && length <= device.MaxBufferLength && length <= int.MaxValue, MetalReason.Oversize, (shape, length))
           select (texel, stride, (long)length);

    private static unsafe Fin<IMTLTexture> Copied(IMTLTexture texture, nint target, nint start, int stride, int width, int height) {
        nint first = stride < 0 ? start - (nint)(height - 1) * stride : start;
        int pitch = (int)texture.BufferBytesPerRow;
        _ = Parallel.For(0, height, row =>
            new ReadOnlySpan<byte>((byte*)first + (nint)row * stride, width).CopyTo(new Span<byte>((byte*)target + (nint)row * pitch, width)));
        return Fin.Succ(texture);
    }

    private static Fin<T> Filled<T>(T resource, Func<T, Fin<IMTLTexture>> write) where T : IDisposable
        => Try.lift(() => write(resource)).Run().Map(_ => resource)
            .MapFail(error => Try.lift(resource.Dispose).Run().Match(Succ: _ => error, Fail: cleanup => error + cleanup));

    private static Fin<int> TexelBytes(MTLPixelFormat format) => format switch {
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
        _ => Fault.Of(ImagingReason.Unsupported, format),
    };

    private Fin<TextureLease> Leased(TextureShape shape, MTLStorageMode storage, nuint stride = 0) {
        using MTLTextureDescriptor descriptor = new() {
            TextureType = MTLTextureType.k2D, PixelFormat = shape.Format, Width = (nuint)shape.Extent.Width, Height = (nuint)shape.Extent.Height, StorageMode = storage, Usage = shape.Usage,
        };
        SpareShape allocation = SpareShape.Of(descriptor, stride);
        lock (_gate)
            return _disposed ? Error.New(new ObjectDisposedException(nameof(TexturePool))) : Spare<IMTLTexture>(allocation)
                .Match(Some: Fin.Succ, None: () => stride == 0 ? Allocated(descriptor) : Linear(descriptor, stride))
                .Map(texture => new TextureLease(texture, shape, (returned, reusable) => Returned(allocation, returned, reusable)));
    }

    private Fin<IMTLTexture> Linear(MTLTextureDescriptor descriptor, nuint stride) {
        using IMTLBuffer? storage = device.CreateBuffer(stride * descriptor.Height, MTLResourceOptions.HazardTrackingModeTracked);
        return Optional(storage?.CreateTexture(descriptor, 0, stride)).ToFin(Fault.Of(MetalReason.Refused, (descriptor.Width, descriptor.Height, descriptor.PixelFormat, stride)));
    }

    private Unit Returned(SpareShape shape, IMTLTexture texture, bool reusable) {
        lock (_gate)
            return reusable && !_disposed ? ReturnedSpare(shape, texture) : Discarded(texture, shape.StorageOf(texture));
    }

    private Unit ReturnedSpare(SpareShape shape, IMTLTexture texture) {
        long use = ++_uses;
        _spares.Add(Idle(shape, texture, use));
        return Trimmed(use);
    }

    internal Fin<IMTLBuffer> Private(nuint length)
        => Optional(device.CreateBuffer(length, MTLResourceOptions.StorageModePrivate | MTLResourceOptions.HazardTrackingModeTracked)).ToFin(Fault.Of(MetalReason.Refused, length));

    internal static Fin<IMTLTexture> WithImage(PixelExtent extent, int channels, MTLStorageMode storage, Func<MTLTextureDescriptor, Fin<IMTLTexture>> allocate,
        TargetKind kind = TargetKind.Written)
        => Bounded(extent).Bind(bounded => {
            using MPSImageDescriptor layout = Describe(bounded, channels, kind);
            int layers = (channels + 3) / 4;
            using MTLTextureDescriptor descriptor = new() {
                TextureType = layers > 1 ? MTLTextureType.k2DArray : MTLTextureType.k2D, PixelFormat = layout.PixelFormat,
                Width = layout.Width, Height = layout.Height, ArrayLength = (nuint)layers, Usage = layout.Usage, StorageMode = storage,
            };
            return allocate(descriptor);
        });

    private static MPSImageDescriptor Describe(
        PixelExtent extent, int channels, TargetKind kind, MPSImageFeatureChannelFormat format = MPSImageFeatureChannelFormat.Float32)
        => MPSImageDescriptor.GetImageDescriptor(
            format, (nuint)extent.Width, (nuint)extent.Height, (nuint)channels, 1,
            MTLTextureUsage.ShaderRead | MTLTextureUsage.RenderTarget | kind switch {
                TargetKind.Written => MTLTextureUsage.ShaderWrite,
                TargetKind.Drawn => MTLTextureUsage.Unknown,
            });

    internal Fin<IMTLTexture> Allocated(MTLTextureDescriptor descriptor)
        => Optional(device.CreateTexture(descriptor)).ToFin(Fault.Of(MetalReason.Refused, (descriptor.Width, descriptor.Height, descriptor.ArrayLength, descriptor.PixelFormat)));

    // --- [UPLOADS]

    private Fin<IMTLTexture> Upload(PixelExtent extent, Func<IMTLTexture, Fin<IMTLTexture>> write)
        => WithImage(extent, 4, MTLStorageMode.Shared, Allocated).Bind(texture => Filled(texture, write));

    internal Fin<IMTLTexture> Uploaded(PixelFrame frame) => Upload(frame.Extent, texture => Written(texture, frame));

    public static Fin<IMTLTexture> Written(IMTLTexture texture, PixelFrame frame) => Written(texture, frame, None);

    private static Fin<IMTLTexture> Written(IMTLTexture texture, PixelFrame frame, Option<ColorEncoding> straightEncoding)
        => Fault.Unless(
                texture is { StorageMode: MTLStorageMode.Shared or MTLStorageMode.Managed, PixelFormat: MTLPixelFormat.RGBA32Float, TextureType: MTLTextureType.k2D }
                    && texture.Width == (nuint)frame.Extent.Width && texture.Height == (nuint)frame.Extent.Height,
                MetalReason.Mismatch, (texture.StorageMode, texture.PixelFormat, texture.Width, texture.Height, frame.Extent))
            .Bind(_ => ColorPixels.Read(frame, pixels => Replaced(texture, pixels, frame.Extent), straightEncoding));

    internal Fin<IMTLTexture> Uploaded(PixelTable table)
        => PixelExtent.Validated(table.Width, table.Texels.Length / table.Width)
            .Bind(extent => Upload(extent, texture => Fin.Succ(Replaced(texture, table.Texels.AsSpan(), extent))));

    internal Fin<IMTLTexture> Uploaded(Lut3D table) => Uploaded(table, static lattice => lattice.Data);

    internal Fin<IMTLTexture> Uploaded(Lut1D table) => Uploaded(table, static curve => curve.Data);

    private Fin<IMTLTexture> Uploaded<T>(T table, Func<T, ReadOnlySpan<float>> colors)
        => Folded(colors(table).Length / 3).Bind(extent => Upload(extent, texture => {
            using SpanOwner<Vector4> texels = SpanOwner<Vector4>.Allocate(extent.Width * extent.Height, AllocationMode.Clear);
            ReadOnlySpan<float> data = colors(table);
            ReadOnlySpan2D<float> rows = data.AsSpan2D(data.Length / 3, 3);
            rows.CopyTo(MemoryMarshal.Cast<Vector4, float>(texels.Span[..rows.Height]).AsSpan2D(rows.Height, 4)[.., ..3]);
            return Fin.Succ(Replaced(texture, texels.Span, extent));
        }));

    private static IMTLTexture Replaced(IMTLTexture texture, ReadOnlySpan<Vector4> texels, PixelExtent extent) {
        fixed (Vector4* start = texels)
            return Replaced(texture, (nint)start, extent, ColorPixels.RowBytes(extent));
    }

    private static IMTLTexture Replaced(IMTLTexture texture, nint start, PixelExtent extent, int stride) {
        texture.ReplaceRegion(MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0, start, (nuint)stride);
        return texture;
    }

    // --- [DIGESTS]

    public static UInt128 Digest(PixelFrame frame)
        => Memoized(frame, static held => {
            XxHash128 digest = new XxHash128().Integer(held.Origin.X).Integer(held.Origin.Y).ExtentValue(held.Size).ExtentValue(held.Extent);
            ColorMetadata.FromContent(held.Content).AppendDigest(digest);
            return digest.Bytes(MemoryMarshal.AsBytes(held.Block));
        });

    internal static UInt128 PathDigest(ImageSource.File file) => FileKey(file).GetCurrentHashAsUInt128();

    internal static UInt128 Digest(ImageSource.File file, FileInfo stamp)
        => FileKey(file).Flag(stamp.Exists).Integer(stamp.LastWriteTimeUtc.Ticks).Integer(stamp.Exists ? stamp.Length : 0L).GetCurrentHashAsUInt128();

    private static XxHash128 FileKey(ImageSource.File file)
        => file.Layer.Fold(new XxHash128().Text(file.Path).Flag(file.Layer.IsSome), static (digest, layer) => digest.Text(layer))
            .Optional(file.Content, static (digest, content) => ColorMetadata.FromContent(content).AppendDigest(digest));

    internal static UInt128 Digest(PixelTable table) => Memoized(table, static held => new XxHash128().Integer(held.Width).Bytes(MemoryMarshal.AsBytes(held.Texels.AsSpan())));

    internal static UInt128 Digest(Lut3D table)
        => Memoized(table, static held => new XxHash128().Integer(held.Size)
            .Vector(held.DomainMinimum).Vector(held.DomainMaximum).Bytes(MemoryMarshal.AsBytes(held.Data)));

    internal static UInt128 Digest(Lut1D table)
        => Memoized(table, static held => new XxHash128().Integer(held.Length).Flag(held.HalfDomain)
            .Vector(held.DomainMinimum).Vector(held.DomainMaximum).Bytes(MemoryMarshal.AsBytes(held.Data)));

    private static UInt128 Memoized<T>(T value, Func<T, XxHash128> fields) where T : class
        => s_memo.GetOrAdd(value, static (held, fields) => new StrongBox<UInt128>(fields((T)held).GetCurrentHashAsUInt128()), fields).Value;

    // --- [CLEANUP]

    public void Dispose() {
        lock (_gate) {
            _disposed = true;
            Evicted(_entries.Where(static entry => entry.Value.Holds is 0));
            ShedPrefix(_spares.Count);
        }
    }
}
