using System.Collections.Generic;
using System.ComponentModel;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Pictures;
using Rasm.Storage.Digests;
using TinyEXR;

namespace Rasm.Metal.Textures;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct SpareShape(
    nuint Length, MTLPixelFormat Format = default, MTLTextureType Type = default, MTLTextureUsage Usage = default, MTLResourceOptions Options = default,
    nuint Width = 0, nuint Height = 0, nuint Depth = 0, nuint Levels = 0, nuint Samples = 0, nuint RowBytes = 0,
    MTLTextureSwizzleChannels Swizzle = default, MTLTextureCompressionType Compression = default, bool Optimized = false, MTLSparsePageSize PageSize = default) {
    internal static SpareShape Of(MTLTextureDescriptor texture, nuint rowBytes)
        => new(texture.ArrayLength, texture.PixelFormat, texture.TextureType, texture.Usage, texture.ResourceOptions, texture.Width, texture.Height, texture.Depth,
            texture.MipmapLevelCount, texture.SampleCount, rowBytes, texture.Swizzle, texture.CompressionType, texture.AllowGpuOptimizedContents, texture.PlacementSparsePageSize);
}

public sealed class TexturePool : IDisposable {
    private readonly record struct Spare(SpareShape Shape, IMTLResource Resource, long Bytes, long Turn);

    [Description("Longest side of a picture, which is as far as the kernels reach")]
    public const int MaximumExtent = (int)ShadingTypes.grid_longest_side;
    private const long IdleTurns = 1L << 4;

    private readonly Lock _gate = new();
    private readonly List<Spare> _spares = [];
    private GCHandle<TexturePool> _native;
    private LanguageExt.HashSet<NativeHandle> _lent;
    private long _turn;
    private bool _disposed;

    public IMTLDevice Device { get; }

    [Description("Longest side of a texture on this GPU")]
    public int LargestSide => Device.SupportsFamily(MTLGpuFamily.Apple10) ? 1 << 15 : 1 << 14;

    [Description("Bytes everything on the device may take together. A lease that needs more frees what is idle here, and is refused where that leaves too little")]
    public long Budget {
        get {
            lock (_gate)
                return field;
        }
        set {
            lock (_gate) {
                field = long.Max(value, 0L);
                ignore(Shed());
            }
        }
    }

    [Description("Bytes a lease can take now, with what is idle here counted as free")]
    public long Available {
        get {
            lock (_gate)
                return long.Max(Free + _spares.Sum(static spare => spare.Bytes) + Contents.IdleBytes, 0L);
        }
    }

    [Description("Room as a native function and the context to call it with, for a library that allocates on this device. Good for as long as the renderer that lent the pool")]
    public (nint Function, nint Context) NativeRoom {
        get {
            unsafe {
                return ((nint)(delegate* unmanaged[Cdecl]<void*, ulong, ulong>)&Asked, GCHandle<TexturePool>.ToIntPtr(_native));
            }
        }
    }

    internal TextureCache Contents { get; }

    private long Free => Budget - (long)Device.CurrentAllocatedSize;

    internal TexturePool(IMTLDevice device) {
        Device = device;
        Contents = new TextureCache(this, _gate);
        _native = new GCHandle<TexturePool>(this);
        Budget = (long)device.RecommendedMaxWorkingSetSize;
    }

    // --- [MEMORY]

    [Description("Frees what is idle here until this many bytes fit, and answers how many can be allocated now. Ask it before taking memory the pool does not lease")]
    public long Room(long bytes) {
        lock (_gate) {
            ignore(Shed(bytes));
            return long.Max(Free, 0L);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe ulong Asked(void* context, ulong bytes) => (ulong)GCHandle<TexturePool>.FromIntPtr((nint)context).Target.Room(long.CreateSaturating(bytes));

    // --- [TEXTURES]

    [Description("Texture private to the GPU")]
    public Fin<TextureLease> Leased(TextureShape shape) => Leased(shape, MTLStorageMode.Private);

    [Description("Texture filled from a frame. Colors are associated with their alpha unless an encoding asks for them straight and converted to it")]
    public Fin<TextureLease> Leased(PixelFrame frame, Option<ColorEncoding> straight = default)
        => Leased(new TextureShape(frame.Extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead), MTLStorageMode.Shared, digest: Some(Digest(frame, straight)))
            .Bind(lease => Filled(lease, texture => Written(texture, frame, straight)));

    [Description("Texture filled from a picture a band at a time, with colors associated with their alpha, so that a large one never stands in memory twice")]
    public IO<TextureLease> Leased(PixelStream pixels, Option<UInt128> digest = default)
        => IO.lift(() => Leased(new TextureShape(pixels.Extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead), MTLStorageMode.Shared, digest: digest)).Transferring(
            lease => pixels.ReadRows(AlphaConvention.Associated, (top, rows) => Replaced(lease.Texture, top, rows)).Map(_ => lease),
            static lease => IO.lift(lease.Dispose));

    [Description("Texture the CPU reads and writes in place, filled from rows of whole texels")]
    public Fin<TextureLease> Leased<T>(TextureShape shape, ReadOnlySpan2D<T> rows, bool bottomUp = false) where T : unmanaged {
        (int height, long bytes) = (rows.Height, (long)rows.Width * Unsafe.SizeOf<T>());
        Fin<TextureLease> lease = TexelBytes(shape.Format)
            .Bind(texel => Fault.Unless((height, bytes) == (shape.Extent.Height, (long)shape.Extent.Width * texel), ImagingReason.Range, (height, bytes, shape.Extent, shape.Format)))
            .Bind(_ => Mapped(shape));
        if (lease is Fin<TextureLease>.Succ({ Texture: var texture })) {
            using NSAutoreleasePool pool = new();
            using IMTLBuffer? storage = texture.Buffer;
            for (int y = 0; y < height; y++)
                rows.GetRowSpan(bottomUp ? height - 1 - y : y).CopyTo(Values<T>(storage, texture.BufferOffset + (nuint)y * texture.BufferBytesPerRow, rows.Width));
        }

        return lease;
    }

    [Description("Texture the CPU reads and writes in place, holding whatever was there before")]
    public Fin<TextureLease> Mapped(TextureShape shape) => LinearLayout(shape).Bind(layout => Leased(shape, MTLStorageMode.Shared, layout.Stride));

    [Description("Bytes a mapped texture of this shape takes")]
    public Fin<long> MappedBytes(TextureShape shape) => LinearLayout(shape).Map(static layout => layout.Length);

    internal Fin<TextureLease> Leased(PixelExtent extent, int channels, TargetKind kind, MTLStorageMode storage = MTLStorageMode.Private) {
        using MPSImageDescriptor layout = Describe(extent, channels, kind);
        int layers = (channels + 3) / 4;
        using MTLTextureDescriptor descriptor = new() {
            TextureType = layers > 1 ? MTLTextureType.k2DArray : MTLTextureType.k2D, PixelFormat = layout.PixelFormat,
            Width = layout.Width, Height = layout.Height, ArrayLength = (nuint)layers, Usage = layout.Usage, StorageMode = storage,
        };
        return Leased(descriptor);
    }

    internal Fin<TextureLease> Leased(PixelTable table)
        => PixelExtent.Validated(table.Width, table.Texels.Length / table.Width).Bind(extent => Leased(extent, texture => Replaced(texture, 0, table.Texels.AsSpan())));

    internal Fin<TextureLease> Leased(Lut3D table) => Leased(table, static lattice => lattice.Data);

    internal Fin<TextureLease> Leased(Lut1D table) => Leased(table, static curve => curve.Data);

    private Fin<TextureLease> Leased<T>(T table, Func<T, ReadOnlySpan<float>> colors)
        => Folded(colors(table).Length / 3).Bind(extent => Leased(extent, texture => {
            using SpanOwner<Vector4> texels = SpanOwner<Vector4>.Allocate(extent.Width * extent.Height, AllocationMode.Clear);
            ReadOnlySpan<float> data = colors(table);
            ReadOnlySpan2D<float> rows = data.AsSpan2D(data.Length / 3, 3);
            rows.CopyTo(MemoryMarshal.Cast<Vector4, float>(texels.Span[..rows.Height]).AsSpan2D(rows.Height, 4)[.., ..3]);
            return Replaced(texture, 0, texels.Span);
        }));

    private Fin<TextureLease> Leased(PixelExtent extent, Func<IMTLTexture, IMTLTexture> write)
        => Leased(new TextureShape(extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead), MTLStorageMode.Shared)
            .Bind(lease => Filled(lease, texture => Fin.Succ(write(texture))));

    private Fin<TextureLease> Leased(TextureShape shape, MTLStorageMode storage, nuint stride = 0, Option<UInt128> digest = default) {
        using MTLTextureDescriptor descriptor = new() {
            TextureType = MTLTextureType.k2D, PixelFormat = shape.Format, Width = (nuint)shape.Extent.Width, Height = (nuint)shape.Extent.Height, StorageMode = storage, Usage = shape.Usage,
        };
        return Leased(descriptor, stride, digest);
    }

    internal Fin<TextureLease> Leased(MTLTextureDescriptor descriptor, nuint stride = 0, Option<UInt128> digest = default)
        => from extent in PixelExtent.Validated((int)descriptor.Width, (int)descriptor.Height).Bind(Held)
           from hold in Taken(SpareShape.Of(descriptor, stride),
               () => stride is 0 ? Device.GetHeapTextureSizeAndAlign(descriptor).Size : stride * descriptor.Height,
               () => stride is 0 ? Device.CreateTexture(descriptor) : Linear(descriptor, stride))
           select new TextureLease(hold, new TextureShape(extent, descriptor.PixelFormat, descriptor.Usage), digest);

    private IMTLTexture? Linear(MTLTextureDescriptor descriptor, nuint stride) {
        using IMTLBuffer? storage = Device.CreateBuffer(stride * descriptor.Height, MTLResourceOptions.HazardTrackingModeTracked);
        return storage?.CreateTexture(descriptor, 0, stride);
    }

    // --- [BUFFERS]

    [Description("Buffer of at least this many bytes, holding whatever was there before")]
    public Fin<BufferLease> Leased(nuint length, MTLResourceOptions options = MTLResourceOptions.StorageModePrivate | MTLResourceOptions.HazardTrackingModeTracked) {
        nuint capacity = Device.GetHeapBufferSizeAndAlignWithLength(length, options).Size;
        return Fault.Unless(length <= Device.MaxBufferLength, MetalReason.Oversize, length)
            .Bind(_ => Taken(new SpareShape(capacity, Options: options), () => capacity, () => Device.CreateBuffer(capacity, options)))
            .Map(hold => new BufferLease(hold, length));
    }

    [Description("Buffer the CPU reads and writes in place, filled from these values")]
    public Fin<BufferLease> Leased<T>(ReadOnlySpan<T> contents) where T : unmanaged {
        Fin<BufferLease> lease = Leased((nuint)contents.Length * (nuint)Unsafe.SizeOf<T>(), MTLResourceOptions.StorageModeShared | MTLResourceOptions.HazardTrackingModeTracked);
        if (lease is Fin<BufferLease>.Succ({ Buffer: var buffer }))
            contents.CopyTo(Values<T>(buffer, 0, contents.Length));
        return lease;
    }

    private static unsafe Span<T> Values<T>(IMTLBuffer? buffer, nuint offset, int length) where T : unmanaged => new((byte*)(buffer?.Contents ?? 0) + offset, length);

    // --- [ALLOCATION]

    private Fin<ResourceHold<T>> Taken<T>(SpareShape shape, Func<nuint> bytes, Func<T?> allocate) where T : class, IMTLResource {
        lock (_gate) {
            long turn = _turn;
            return _disposed ? Error.New(new ObjectDisposedException(nameof(TexturePool))) : Reused<T>(shape)
                .Match(Some: Fin.Succ, None: () => Fits((long)bytes()).Bind(_ => Optional(allocate()).ToFin(Fault.Of(MetalReason.Refused, shape))))
                .Map(resource => new ResourceHold<T>(resource, (ended, reusable) => Returned(shape, ended, reusable, turn)));
        }
    }

    private Option<T> Reused<T>(SpareShape shape) where T : class, IMTLResource
        => _spares.FindLastIndex(spare => spare.Shape == shape) switch {
            < 0 => None,
            var index => Reused<T>(index),
        };

    private T Reused<T>(int index) where T : class, IMTLResource {
        IMTLResource resource = _spares[index].Resource;
        _spares.RemoveAt(index);
        _ = Restored(resource);
        return (T)resource;
    }

    private Fin<Unit> Fits(long bytes) {
        long room = Room(bytes);
        return Fault.Unless(bytes <= room, MetalReason.OutOfMemory, (Needed: bytes, Room: room));
    }

    private Unit Returned(SpareShape shape, IMTLResource resource, bool reusable, long turn) {
        lock (_gate)
            return reusable && !_disposed ? Spared(shape, resource, turn) : Discarded(resource);
    }

    private Unit Spared(SpareShape shape, IMTLResource resource, long turn) {
        _turn = long.Max(_turn, turn + 1L);
        _spares.Add(new Spare(shape, resource, Idled(resource), _turn));
        return Shed();
    }

    private Unit Shed(long bytes = 0L) {
        using NSAutoreleasePool pool = new();
        (long needed, int count) = toSeq(_spares).FoldWhile(
            (Needed: bytes - Free, Count: 0),
            static (state, spare) => (state.Needed - spare.Bytes, state.Count + 1),
            step => step.State.Needed > 0L || step.Value.Turn < _turn - IdleTurns);
        _spares.Take(count).AsIterable().Iter(spare => Discarded(spare.Resource));
        _spares.RemoveRange(0, count);
        return needed > 0L ? Contents.Shed(needed) : unit;
    }

    private Unit Discarded(IMTLResource resource) {
        _lent = _lent.Remove(resource.Handle);
        return fun(resource.Dispose)();
    }

    // --- [PURGEABILITY]

    internal Unit Lent(Seq<NativeHandle> resources) {
        lock (_gate)
            return ignore(_lent = _lent.TryAddRange(resources));
    }

    internal long Idled(IMTLResource resource) {
        bool lent = _lent.Contains(resource.Handle);
        return Stored(resource, storage => {
            _ = lent ? MTLPurgeableState.KeepCurrent : storage.SetPurgeableState(MTLPurgeableState.Volatile);
            return (long)storage.AllocatedSize;
        });
    }

    internal bool Restored(IMTLResource resource)
        => _lent.Contains(resource.Handle) || Stored(resource, static storage => storage.SetPurgeableState(MTLPurgeableState.NonVolatile)) is not MTLPurgeableState.Empty;

    private static T Stored<T>(IMTLResource resource, Func<IMTLResource, T> read) {
        using NSAutoreleasePool pool = new();
        using IMTLBuffer? buffer = (resource as IMTLTexture)?.Buffer;
        return read((IMTLResource?)buffer ?? resource);
    }

    // --- [LAYOUTS]

    internal static Fin<PixelExtent> Folded(int count)
        => Fault.Unless(count <= (long)MaximumExtent * MaximumExtent, MetalReason.Oversize, count)
            .Bind(_ => PixelExtent.Validated(int.Min(count, MaximumExtent), (int)((count + (long)MaximumExtent - 1) / MaximumExtent)));

    internal static Fin<PixelExtent> Bounded(PixelExtent extent) => Within(extent, MaximumExtent);

    private Fin<PixelExtent> Held(PixelExtent extent) => Within(extent, LargestSide);

    private static Fin<PixelExtent> Within(PixelExtent extent, int side)
        => Fault.Unless(extent.Width <= side && extent.Height <= side, MetalReason.Oversize, (extent.Width, extent.Height, side)).Map(_ => extent);

    internal static MPSTemporaryImage Temporary(MPSCommandBuffer buffer, PixelExtent extent, int readers, int channels, MPSImageFeatureChannelFormat format) {
        using MPSImageDescriptor descriptor = Describe(extent, channels, TargetKind.Written, format);
        MPSTemporaryImage image = MPSTemporaryImage.GetTemporaryImage(buffer, descriptor);
        image.ReadCount = (nuint)readers;
        return image;
    }

    private Fin<(nuint Stride, long Length)> LinearLayout(TextureShape shape)
        => from extent in Held(shape.Extent)
           from texel in TexelBytes(shape.Format)
           let alignment = Device.GetMinimumLinearTextureAlignment(shape.Format)
           let stride = alignment is 0 ? 0 : ((nuint)extent.Width * (nuint)texel + alignment - 1) / alignment * alignment
           let length = stride * (nuint)extent.Height
           from fits in Fault.Unless(length > 0 && length <= Device.MaxBufferLength, MetalReason.Oversize, (shape, length))
           select (stride, (long)length);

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

    private static MPSImageDescriptor Describe(
        PixelExtent extent, int channels, TargetKind kind, MPSImageFeatureChannelFormat format = MPSImageFeatureChannelFormat.Float32)
        => MPSImageDescriptor.GetImageDescriptor(
            format, (nuint)extent.Width, (nuint)extent.Height, (nuint)channels, 1,
            MTLTextureUsage.ShaderRead | MTLTextureUsage.RenderTarget | kind switch {
                TargetKind.Written => MTLTextureUsage.ShaderWrite,
                TargetKind.Drawn => MTLTextureUsage.Unknown,
            });

    // --- [UPLOADS]

    public static Fin<IMTLTexture> Written(IMTLTexture texture, PixelFrame frame, Option<ColorEncoding> straight = default)
        => Fault.Unless(
                texture is { StorageMode: MTLStorageMode.Shared or MTLStorageMode.Managed, PixelFormat: MTLPixelFormat.RGBA32Float, TextureType: MTLTextureType.k2D }
                    && texture.Width == (nuint)frame.Extent.Width && texture.Height == (nuint)frame.Extent.Height,
                MetalReason.Mismatch, (texture.StorageMode, texture.PixelFormat, texture.Width, texture.Height, frame.Extent))
            .Bind(_ => frame.Read(straight.IsSome ? AlphaConvention.Straight : AlphaConvention.Associated, (top, rows) => Replaced(texture, top, rows), straight))
            .Map(_ => texture);

    private static Fin<TextureLease> Filled(TextureLease lease, Func<IMTLTexture, Fin<IMTLTexture>> write)
        => Try.lift(() => write(lease.Texture)).Run().Map(_ => lease).MapFail(error => fun(lease.Dispose)().Return(error));

    private static IMTLTexture Replaced(IMTLTexture texture, int top, ReadOnlySpan<Vector4> rows) {
        nuint stride = texture.Width * (nuint)Unsafe.SizeOf<Vector4>();
        fixed (Vector4* start = rows)
            texture.ReplaceRegion(MTLRegion.Create2D(0, top, (nint)texture.Width, rows.Length / (nint)texture.Width), 0, (nint)start, stride);
        return texture;
    }

    // --- [DIGESTS]

    private static UInt128 Digest(PixelFrame frame, Option<ColorEncoding> straight)
        => straight.Map(encoding => {
            XxHash128 digest = new XxHash128().Integer(frame.Digest);
            encoding.AppendDigest(digest);
            return digest.GetCurrentHashAsUInt128();
        }).IfNone(() => frame.Digest);

    // --- [CLEANUP]

    void IDisposable.Dispose() {
        lock (_gate) {
            _disposed = true;
            ignore(Contents.Close());
            _spares.AsIterable().Iter(spare => Discarded(spare.Resource));
            _spares.Clear();
            _native.Dispose();
        }
    }
}
