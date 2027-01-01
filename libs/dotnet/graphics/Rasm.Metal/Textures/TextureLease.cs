using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Textures;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct TextureShape(PixelExtent Extent, MTLPixelFormat Format, MTLTextureUsage Usage);

internal sealed class ResourceHold<T> where T : class, IMTLResource {
    private readonly record struct Count(int Prior, int Current, bool Reusable);

    private readonly Func<T, bool, Unit>? _ended;
    private readonly Atom<Count> _count;
    private T? _resource;

    internal T Resource => Volatile.Read(ref _resource) ?? throw new ObjectDisposedException(typeof(T).Name);

    internal ResourceHold(T resource, Func<T, bool, Unit>? ended = null) : this(resource, ended, Atom(new Count(0, 1, Reusable: true))) { }

    private ResourceHold(T resource, Func<T, bool, Unit>? ended, Atom<Count> count) => (_resource, _ended, _count) = (resource, ended, count);

    internal static ResourceHold<T> Lent(T resource, IDisposable? owner)
        => new(resource, owner is null ? null : (_, _) => fun(owner.Dispose)());

    internal Option<ResourceHold<T>> Retained()
        => Volatile.Read(ref _resource) is { } resource && _count.Swap(static count => count.Current is > 0 and < int.MaxValue
                ? count with { Prior = count.Current, Current = count.Current + 1 }
                : count with { Prior = 0 }).Prior > 0
            ? Some(new ResourceHold<T>(resource, _ended, _count))
            : None;

    internal T UsedBy<TLease>(GpuCommands commands, Option<TLease> lease) where TLease : IDisposable {
        TLease user = lease.IfNone(static () => throw new ObjectDisposedException(typeof(T).Name));
        try {
            T resource = Resource;
            ignore(commands.Keep(user));
            return resource;
        } catch {
            user.Dispose();
            throw;
        }
    }

    internal T Detached()
        => Volatile.Read(ref _resource) is { } resource && _count.Swap(static count => count with { Reusable = false }).Current > 0
            ? resource
            : throw new ObjectDisposedException(typeof(T).Name);

    internal void Release()
        => ignore(Interlocked.Exchange(ref _resource, value: null) is { } resource
            && _count.Swap(static count => count with { Prior = count.Current, Current = count.Current - 1 }) is { Prior: 1, Reusable: var reusable }
                ? _ended?.Invoke(resource, reusable) ?? unit
                : unit);
}

public sealed class TextureLease : IGpuResource, IDisposable {
    private readonly ResourceHold<IMTLTexture> _hold;
    private readonly Lazy<(nint Start, int Stride, int Bytes)> _mapped;

    public TextureShape Shape { get; }
    public Option<UInt128> Digest { get; }

    public IMTLTexture Texture => _hold.Resource;
    Option<UInt128> IGpuResource.Version => Digest;

    internal TextureLease(ResourceHold<IMTLTexture> hold, TextureShape shape, Option<UInt128> digest = default) {
        (_hold, Shape, Digest) = (hold, shape, digest);
        IMTLTexture texture = hold.Resource;
        _mapped = new(() => texture.Buffer is { } storage
            ? (storage.Contents + (nint)texture.BufferOffset, (int)texture.BufferBytesPerRow, checked(shape.Extent.Width * TexturePool.TexelBytes(shape.Format).ThrowIfFail()))
            : throw Fault.Of(MetalReason.Mismatch, (shape, texture.StorageMode)).ToErrorException());
    }

    private TextureLease(ResourceHold<IMTLTexture> hold, TextureLease source) => (_hold, Shape, Digest, _mapped) = (hold, source.Shape, source.Digest, source._mapped);

    public static TextureLease Lent(IMTLTexture texture, Option<UInt128> digest = default, IDisposable? owner = null)
        => new(ResourceHold<IMTLTexture>.Lent(texture, owner),
            new TextureShape(texture.Dimensions.ThrowIfFail(), texture.PixelFormat, texture.Usage), digest);

    public Option<TextureLease> Retain() => _hold.Retained().Map(hold => new TextureLease(hold, this));

    public unsafe Span2D<T> Texels<T>() where T : unmanaged {
        _ = Texture;
        (nint start, int stride, int bytes) = _mapped.Value;
        return bytes % sizeof(T) is 0 && stride % sizeof(T) is 0
            ? new((void*)start, Shape.Extent.Height, bytes / sizeof(T), (stride - bytes) / sizeof(T))
            : throw Fault.Of(MetalReason.Mismatch, (Shape, stride, typeof(T))).ToErrorException();
    }

    public IMTLTexture UsedBy(GpuCommands commands) => _hold.UsedBy(commands, Retain());
    public IMTLTexture Detached() => _hold.Detached();

    public void Dispose() => _hold.Release();
}

public sealed class BufferLease : IGpuResource, IDisposable {
    private readonly ResourceHold<IMTLBuffer> _hold;

    public nuint Length { get; }
    public Option<UInt128> Digest { get; }

    public IMTLBuffer Buffer => _hold.Resource;
    Option<UInt128> IGpuResource.Version => Digest;

    internal BufferLease(ResourceHold<IMTLBuffer> hold, nuint length, Option<UInt128> digest = default) => (_hold, Length, Digest) = (hold, length, digest);

    public static BufferLease Lent(IMTLBuffer buffer, Option<UInt128> digest = default, IDisposable? owner = null)
        => new(ResourceHold<IMTLBuffer>.Lent(buffer, owner), buffer.Length, digest);

    public Option<BufferLease> Retain() => _hold.Retained().Map(hold => new BufferLease(hold, Length, Digest));
    public IMTLBuffer UsedBy(GpuCommands commands) => _hold.UsedBy(commands, Retain());
    public IMTLBuffer Detached() => _hold.Detached();

    public void Dispose() => _hold.Release();
}
