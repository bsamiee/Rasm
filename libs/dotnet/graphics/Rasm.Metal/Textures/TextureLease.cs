using System.ComponentModel;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Textures;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct TextureShape(PixelExtent Extent, MTLPixelFormat Format, MTLTextureUsage Usage);

internal sealed class ResourceHold<T> : IDisposable where T : class, IMTLResource {
    private readonly record struct Count(int Prior, int Current, bool Reusable);

    private readonly Func<T, bool, Unit>? _ended;
    private readonly Atom<Count> _count;
    private int _released;

    internal T Resource { get; }

    internal ResourceHold(T resource, Func<T, bool, Unit>? ended = null) : this(resource, ended, Atom(new Count(0, 1, Reusable: true))) { }

    private ResourceHold(T resource, Func<T, bool, Unit>? ended, Atom<Count> count) => (Resource, _ended, _count) = (resource, ended, count);

    internal Option<ResourceHold<T>> Retained()
        => Volatile.Read(ref _released) is 0 && _count.Swap(static count => count.Current is > 0 and < int.MaxValue
                ? count with { Prior = count.Current, Current = count.Current + 1 }
                : count with { Prior = 0 }).Prior > 0
            ? Some(new ResourceHold<T>(Resource, _ended, _count))
            : None;

    internal T UsedBy(GpuCommands commands) {
        ResourceHold<T> user = Retained().IfNone(static () => throw new ObjectDisposedException(typeof(T).Name));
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

    public void Dispose()
        => ignore(Interlocked.Exchange(ref _released, 1) is 0
            && _count.Swap(static count => count with { Prior = count.Current, Current = count.Current - 1 }) is { Prior: 1, Reusable: var reusable }
                ? _ended?.Invoke(Resource, reusable) ?? unit
                : unit);
}

public sealed class TextureLease : IGpuResource, IDisposable {
    private readonly ResourceHold<IMTLTexture> _hold;

    public IMTLTexture Texture => _hold.Resource;
    public TextureShape Shape { get; }

    [Description("Digest of the pixels the texture was filled from or its owner states, and none for a texture the GPU writes")]
    public Option<UInt128> Digest { get; }

    Option<UInt128> IGpuResource.Version => Digest;

    internal TextureLease(ResourceHold<IMTLTexture> hold, TextureShape shape, Option<UInt128> digest = default) => (_hold, Shape, Digest) = (hold, shape, digest);

    [Description("Lease of a texture its caller owns, which no pool takes back. Kernels take one of two or three dimensions, in any format their shader reads")]
    public static Fin<TextureLease> Lent(IMTLTexture texture, Option<UInt128> digest = default)
        => PixelExtent.Validated((int)texture.Width, (int)texture.Height)
            .Map(extent => new TextureLease(new ResourceHold<IMTLTexture>(texture), new TextureShape(extent, texture.PixelFormat, texture.Usage), digest));

    public Option<TextureLease> Retain() => _hold.Retained().Map(hold => new TextureLease(hold, Shape, Digest));

    [Description("The texture, kept out of its pool until these commands end")]
    public IMTLTexture UsedBy(GpuCommands commands) => _hold.UsedBy(commands);

    [Description("The texture, for commands that retain it and nobody can wait for. Its pool lets go of it with the last lease and never reuses it")]
    public IMTLTexture Detached() => _hold.Detached();

    public void Dispose() => _hold.Dispose();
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
    public static BufferLease Lent(IMTLBuffer buffer, Option<UInt128> digest = default) => new(new ResourceHold<IMTLBuffer>(buffer), buffer.Length, digest);

    public Option<BufferLease> Retain() => _hold.Retained().Map(hold => new BufferLease(hold, Length, Digest));

    [Description("The buffer, kept out of its pool until these commands end")]
    public IMTLBuffer UsedBy(GpuCommands commands) => _hold.UsedBy(commands);

    [Description("The buffer, for commands that retain it and nobody can wait for. Its pool lets go of it with the last lease and never reuses it")]
    public IMTLBuffer Detached() => _hold.Detached();

    public void Dispose() => _hold.Dispose();
}
