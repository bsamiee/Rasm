using System.Collections.Generic;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Storage.Digests;
using Rasm.Traversals;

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

    public const int MaximumExtent = ShadingTypes.shading_grid_longest_side;
    private const long IdleTurns = 1L << 4;
    private const MTLTextureUsage Scratch = MTLTextureUsage.ShaderRead | MTLTextureUsage.RenderTarget;

    private readonly Lock _gate = new();
    private readonly List<Spare> _spares = [];
    private GCHandle<TexturePool> _native;
    private LanguageExt.HashSet<NativeHandle> _lent;
    private long _turn;
    private bool _disposed;

    public IMTLDevice Device { get; }

    public int LargestSide => Device.SupportsFamily(MTLGpuFamily.Apple10) ? NativeMethods.imaging_pixel_maximum_texture_side : MaximumExtent;

    public long Budget {
        get {
            lock (_gate)
                return field;
        }

        private set;
    }

    public void SetBudget(long bytes) {
        lock (_gate) {
            Budget = long.Max(bytes, 0L);
            ignore(Shed());
        }
    }

    public long Available {
        get {
            lock (_gate)
                return long.Max(Free + _spares.Sum(static spare => spare.Bytes) + Contents.IdleBytes, 0L);
        }
    }

    internal unsafe scheduling_memory NativeRoom => new() { room = &Asked, context = (void*)GCHandle<TexturePool>.ToIntPtr(_native) };

    internal TextureCache Contents { get; }

    private long Free => Budget - (long)Device.CurrentAllocatedSize;

    internal TexturePool(IMTLDevice device) {
        Device = device;
        Contents = new TextureCache(this, _gate);
        _native = new GCHandle<TexturePool>(this);
        SetBudget((long)device.RecommendedMaxWorkingSetSize);
    }

    // --- [MEMORY]

    public long Room(long bytes) {
        lock (_gate) {
            if (_disposed)
                return 0L;
            ignore(Shed(bytes));
            return long.Max(Free, 0L);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static ulong Asked(void* context, ulong bytes)
        => Try.lift(() => (ulong)GCHandle<TexturePool>.FromIntPtr((nint)context).Target.Room(long.CreateSaturating(bytes))).Run().IfFail(0UL);

    // --- [TEXTURES]

    public Fin<TextureLease> Leased(TextureShape shape) => Leased(shape, MTLStorageMode.Private);

    public Fin<TextureLease> Leased(PixelFrame frame, Option<ColorEncoding> straight = default)
        => frame.Content is PixelContent.Values { Whole: true }
            ? frame.UInt32Samples.ToFin(Fault.Of(ImagingReason.Missing, nameof(PixelFrame.UInt32Samples)))
                .Bind(samples => Leased(new TextureShape(frame.Extent, MTLPixelFormat.R32Uint, MTLTextureUsage.ShaderRead), samples.Span))
            : Leased(new TextureShape(frame.Extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead), MTLStorageMode.Shared, digest: Some(straight.Map(encoding => {
                XxHash128 digest = new XxHash128().Integer(frame.Digest);
                encoding.AppendDigest(digest);
                return digest.GetCurrentHashAsUInt128();
            }).IfNone(() => frame.Digest)))
            .Bind(lease => Filled(lease, texture => Written(texture, frame, straight)));

    public IO<TextureLease> Leased(PixelReader pixels, Option<UInt128> digest = default)
        => IO.lift(() => Leased(new TextureShape(pixels.Extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead), MTLStorageMode.Shared, digest: digest)).Transferring(
            lease => pixels.ReadRows(AlphaConvention.Associated, (top, rows) => Replaced(lease.Texture, top, rows)).Map(_ => lease),
            static lease => IO.lift(lease.Dispose));

    public Fin<TextureLease> Leased<T>(TextureShape shape, ReadOnlySpan2D<T> rows, bool bottomUp = false) where T : unmanaged {
        (int height, long bytes) = (rows.Height, (long)rows.Width * Unsafe.SizeOf<T>());
        Fin<TextureLease> lease = TexelBytes(shape.Format)
            .Bind(texel => Fault.Unless((height, bytes) == (shape.Extent.Height, (long)shape.Extent.Width * texel), ImagingReason.Range, (height, bytes, shape.Extent, shape.Format)))
            .Bind(_ => Mapped(shape));
        if (lease is Fin<TextureLease>.Succ(var filled)) {
            Span2D<T> target = filled.Texels<T>();
            if (bottomUp)
                for (int y = 0; y < height; y++)
                    rows.GetRowSpan(height - 1 - y).CopyTo(target.GetRowSpan(y));
            else
                rows.CopyTo(target);
        }

        return lease;
    }

    public Fin<TextureLease> Mapped(TextureShape shape) => LinearLayout(shape).Bind(layout => Leased(shape, MTLStorageMode.Shared, layout.Stride));

    public Fin<long> MappedBytes(TextureShape shape) => LinearLayout(shape).Map(static layout => layout.Length);

    internal Fin<TextureLease> Leased(PixelExtent extent, int channels, TargetKind kind, MTLStorageMode storage = MTLStorageMode.Private)
        => Leased(new TextureShape(extent, Floats(channels), Scratch | kind switch { TargetKind.Written => MTLTextureUsage.ShaderWrite, TargetKind.Drawn => MTLTextureUsage.Unknown }),
            storage, layers: (channels + 3) / 4);

    internal static MTLPixelFormat Floats(int channels) => channels switch { 1 => MTLPixelFormat.R32Float, 2 => MTLPixelFormat.RG32Float, _ => MTLPixelFormat.RGBA32Float };

    private Fin<TextureLease> Leased(TextureShape shape, MTLStorageMode storage, nuint stride = 0, Option<UInt128> digest = default, int layers = 1) {
        using MTLTextureDescriptor descriptor = new() {
            TextureType = layers > 1 ? MTLTextureType.k2DArray : MTLTextureType.k2D, PixelFormat = shape.Format,
            Width = (nuint)shape.Extent.Width, Height = (nuint)shape.Extent.Height, ArrayLength = (nuint)layers, StorageMode = storage, Usage = shape.Usage,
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

    public Fin<BufferLease> Leased(nuint length, MTLResourceOptions options = MTLResourceOptions.StorageModePrivate | MTLResourceOptions.HazardTrackingModeTracked) {
        nuint capacity = Device.GetHeapBufferSizeAndAlignWithLength(length, options).Size;
        return Fault.Unless(length <= Device.MaxBufferLength, MetalReason.Oversize, length)
            .Bind(_ => Taken(new SpareShape(capacity, Options: options), () => capacity, () => Device.CreateBuffer(capacity, options)))
            .Map(hold => new BufferLease(hold, length));
    }

    public unsafe Fin<BufferLease> Leased<T>(ReadOnlySpan<T> contents) where T : unmanaged {
        Fin<BufferLease> lease = Leased((nuint)contents.Length * (nuint)sizeof(T), MTLResourceOptions.HazardTrackingModeTracked);
        if (lease is Fin<BufferLease>.Succ({ Buffer: var buffer }))
            contents.CopyTo(new Span<T>((void*)buffer.Contents, contents.Length));
        return lease;
    }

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

    internal static Fin<PixelExtent> Bounded(PixelExtent extent) => Within(extent, MaximumExtent);

    private Fin<PixelExtent> Held(PixelExtent extent) => Within(extent, LargestSide);

    private static Fin<PixelExtent> Within(PixelExtent extent, int side)
        => Fault.Unless(extent.Width <= side && extent.Height <= side, MetalReason.Oversize, (extent.Width, extent.Height, side)).Map(_ => extent);

    internal static MPSTemporaryImage Temporary(MPSCommandBuffer buffer, PixelExtent extent, int readers, int channels, MPSImageFeatureChannelFormat format) {
        using MPSImageDescriptor descriptor = MPSImageDescriptor.GetImageDescriptor(
            format, (nuint)extent.Width, (nuint)extent.Height, (nuint)channels, 1, Scratch | MTLTextureUsage.ShaderWrite);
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

    internal static Fin<int> TexelBytes(MTLPixelFormat format)
        => NativeMethods.imaging_pixel_format_layout((ulong)format, 0UL) is { block: { width: 1, height: 1, bytes: var bytes }, sampled: var sampled }
            && (MTLDataType)sampled is not MTLDataType.None ? (int)bytes : Fault.Of(ImagingReason.Unsupported, format);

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
        unsafe {
            fixed (Vector4* start = rows)
                texture.ReplaceRegion(MTLRegion.Create2D(0, top, (nint)texture.Width, rows.Length / (nint)texture.Width), 0, (nint)start, stride);
        }

        return texture;
    }

    // --- [CLEANUP]

    public void Dispose() {
        lock (_gate) {
            if (_disposed)
                return;
            _disposed = true;
            ignore(Contents.Close());
            _spares.AsIterable().Iter(spare => Discarded(spare.Resource));
            _spares.Clear();
            _native.Dispose();
        }
    }
}
