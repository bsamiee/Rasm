using System.ComponentModel;
using System.Runtime.CompilerServices;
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
    private int _released;

    internal T Resource { get; }

    internal ResourceHold(T resource, Func<T, bool, Unit>? ended = null) : this(resource, ended, Atom(new Count(0, 1, Reusable: true))) { }

    private ResourceHold(T resource, Func<T, bool, Unit>? ended, Atom<Count> count) => (Resource, _ended, _count) = (resource, ended, count);

    internal static ResourceHold<T> Lent(T resource, IDisposable? owner)
        => new(resource, owner is null ? null : (_, _) => fun(owner.Dispose)());

    internal Option<ResourceHold<T>> Retained()
        => Volatile.Read(ref _released) is 0 && _count.Swap(static count => count.Current is > 0 and < int.MaxValue
                ? count with { Prior = count.Current, Current = count.Current + 1 }
                : count with { Prior = 0 }).Prior > 0
            ? Some(new ResourceHold<T>(Resource, _ended, _count))
            : None;

    internal T UsedBy<TLease>(GpuCommands commands, Option<TLease> lease) where TLease : IDisposable {
        TLease user = lease.IfNone(static () => throw new ObjectDisposedException(typeof(T).Name));
        try {
            ignore(commands.Keep(user));
            return Resource;
        } catch {
            user.Dispose();
            throw;
        }
    }

    internal T Detached()
        => Volatile.Read(ref _released) is 0 && _count.Swap(static count => count with { Reusable = false }).Current > 0
            ? Resource
            : throw new ObjectDisposedException(typeof(T).Name);

    internal void Release()
        => ignore(Interlocked.Exchange(ref _released, 1) is 0
            && _count.Swap(static count => count with { Prior = count.Current, Current = count.Current - 1 }) is { Prior: 1, Reusable: var reusable }
                ? _ended?.Invoke(Resource, reusable) ?? unit
                : unit);
}

public sealed class TextureLease : IGpuResource, IDisposable {
    private readonly ResourceHold<IMTLTexture> _hold;
    private readonly Lazy<(nint Start, int Stride)> _mapped;

    public IMTLTexture Texture => _hold.Resource;
    public TextureShape Shape { get; }

    [Description("Digest of the pixels the texture was filled from or its owner states, and none for a texture the GPU writes")]
    public Option<UInt128> Digest { get; }

    Option<UInt128> IGpuResource.Version => Digest;

    internal TextureLease(ResourceHold<IMTLTexture> hold, TextureShape shape, Option<UInt128> digest = default) {
        (_hold, Shape, Digest) = (hold, shape, digest);
        _mapped = new(() => hold.Resource is { Buffer: { } storage } texture ? (storage.Contents + (nint)texture.BufferOffset, (int)texture.BufferBytesPerRow)
            : throw Fault.Of(MetalReason.Mismatch, (shape, hold.Resource.StorageMode)).ToErrorException());
    }

    [Description("Lease of a texture its caller owns, which no pool takes back. Kernels take one of two or three dimensions, in any format their shader reads. What the texture stands in can go along, and is disposed of once nothing uses the texture any more")]
    public static TextureLease Lent(IMTLTexture texture, Option<UInt128> digest = default, IDisposable? owner = null)
        => new(ResourceHold<IMTLTexture>.Lent(texture, owner),
            new TextureShape(texture.Dimensions.ThrowIfFail(), texture.PixelFormat, texture.Usage), digest);

    public Option<TextureLease> Retain() => _hold.Retained().Map(hold => new TextureLease(hold, Shape, Digest));

    [Description("Rows of a mapped texture, which the CPU reads and writes in place while no command uses it. A row holds whole texels, or their lanes one by one where T is one lane")]
    public unsafe Span2D<T> Texels<T>() where T : unmanaged {
        int width = Shape.Extent.Width * TexturePool.TexelBytes(Shape.Format).ThrowIfFail() / Unsafe.SizeOf<T>();
        return new((void*)_mapped.Value.Start, Shape.Extent.Height, width, _mapped.Value.Stride / Unsafe.SizeOf<T>() - width);
    }

    [Description("The texture, kept out of its pool until these commands end")]
    public IMTLTexture UsedBy(GpuCommands commands) => _hold.UsedBy(commands, Retain());

    [Description("The texture, for commands that retain it and nobody can wait for. Its pool lets go of it with the last lease and never reuses it")]
    public IMTLTexture Detached() => _hold.Detached();

    public void Dispose() => _hold.Release();
}

public sealed class BufferLease : IGpuResource, IDisposable {
    private readonly ResourceHold<IMTLBuffer> _hold;

    [Description("The buffer, which can be longer than the lease")]
    public IMTLBuffer Buffer => _hold.Resource;

    public nuint Length { get; }
    public Option<UInt128> Digest { get; }

    Option<UInt128> IGpuResource.Version => Digest;

    internal BufferLease(ResourceHold<IMTLBuffer> hold, nuint length, Option<UInt128> digest = default) => (_hold, Length, Digest) = (hold, length, digest);

    [Description("Lease of a buffer its caller owns, which no pool takes back")]
    public static BufferLease Lent(IMTLBuffer buffer, Option<UInt128> digest = default, IDisposable? owner = null)
        => new(ResourceHold<IMTLBuffer>.Lent(buffer, owner), buffer.Length, digest);

    public Option<BufferLease> Retain() => _hold.Retained().Map(hold => new BufferLease(hold, Length, Digest));

    [Description("The buffer, kept out of its pool until these commands end")]
    public IMTLBuffer UsedBy(GpuCommands commands) => _hold.UsedBy(commands, Retain());

    [Description("The buffer, for commands that retain it and nobody can wait for. Its pool lets go of it with the last lease and never reuses it")]
    public IMTLBuffer Detached() => _hold.Detached();

    public void Dispose() => _hold.Release();
}
