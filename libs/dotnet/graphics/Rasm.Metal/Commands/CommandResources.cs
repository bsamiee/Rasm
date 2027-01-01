using System.Collections.Generic;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CommandResources(params IDisposable[] held) : IDisposable {
    private readonly Lock _gate = new();
    private Stack<IDisposable>? _owners = new(held);

    internal T Hold<T>() where T : IDisposable, new() => Hold(new T());

    internal T Hold<T>(T owner) where T : IDisposable {
        ignore(Keep(owner));
        return owner;
    }

    internal Unit Keep(IDisposable owner) {
        lock (_gate) {
            if (_owners is { } owners) {
                owners.Push(owner);
                return unit;
            }
        }

        return fun(owner.Dispose)();
    }

    internal Unit Release(params Seq<Action> finish) {
        Stack<IDisposable>? owners;
        lock (_gate)
            (owners, _owners) = (_owners, null);
        return owners is null ? unit : Released(toSeq(owners), finish);
    }

    internal static Unit Released(Seq<IDisposable> owners, Seq<Action> finish = default)
        => (owners.Map<Action>(static owner => owner.Dispose) + finish).Map(static done => Try.lift(done).Run()).Strict().Traverse(identity).As().Map(static _ => unit).ThrowIfFail();

    public void Dispose() => ignore(Release());
}

internal sealed class CommandCache(TexturePool textures, CommandResources resources, Action finished) {
    private readonly Dictionary<TextureKey, IMTLTexture> _read = [];
    private readonly Dictionary<TextureKey, CachedTexture> _made = [];
    private readonly System.Collections.Generic.HashSet<NativeHandle> _own = [];
    private readonly Dictionary<UInt128, IGpuResource> _opened = [];
    private HashMap<UInt128, UInt128> _observed;

    internal Unit Observe(HashMap<UInt128, UInt128> stamps) {
        _observed += stamps;
        return unit;
    }

    internal Unit Lent(Seq<IMTLTexture> lent) => textures.Lent(lent.Map(static texture => texture.Handle).Filter(_own.Contains));

    // --- [CONTENT]

    internal Option<IMTLTexture> Found(TextureKey key)
        => Optional(_made.GetValueOrDefault(key)).Map(static made => made.Texture.Texture)
            || Optional(_read.GetValueOrDefault(key))
            || textures.Contents.Found(key).Map(found => _read[key] = Rented(found));

    internal IMTLTexture Made(Node node, TextureLease texture)
        => node.Key.Match(Some: key => Made(key, new CachedTexture(texture, node.Ancestors, node.Stamps)), None: () => Rented(texture));

    internal IMTLTexture Filled(TextureKey key, TextureLease texture) => Made(key, new CachedTexture(texture, [], []) { Filled = true });

    private IMTLTexture Made(TextureKey key, CachedTexture made) {
        ignore(Optional(_made.GetValueOrDefault(key)).Iter(prior => resources.Keep(prior.Texture)));
        _made[key] = made;
        return Own(made.Texture);
    }

    internal IO<IGpuResource> Opened(UInt128 key, IO<IGpuResource> opened)
        => IO.lift(() => Optional(_opened.GetValueOrDefault(key))).Bind(held => held.Match(Some: IO.pure, None: () => opened.Map(made => Optional(made as IDisposable).Iter(owner => ignore(resources.Keep(owner))).Return(_opened[key] = made))));

    // --- [SCRATCH]

    internal Fin<IMTLTexture> Texture(MTLTextureDescriptor descriptor) => textures.Leased(descriptor).Map(Rented);
    internal Fin<IMTLBuffer> Buffer(nuint length) => textures.Leased(length).Map(lease => resources.Hold(lease).Buffer);
    internal IO<BufferLease> Uploaded(ReadOnlyMemory<byte> bytes) => IO.lift(() => textures.Leased(bytes.Span).Map(resources.Hold));

    private IMTLTexture Rented(TextureLease lease) => Own(resources.Hold(lease));

    private IMTLTexture Own(TextureLease lease) {
        _ = _own.Add(lease.Texture.Handle);
        return lease.Texture;
    }

    // --- [CLEANUP]

    internal Unit Release(bool published)
        => resources.Release(() => {
            ILookup<bool, (TextureKey Key, CachedTexture Made)> made = _made.ToLookup(row => published || row.Value.Filled, static row => (row.Key, row.Value));
            ignore(CommandResources.Released(toSeq(made[false]).Map<IDisposable>(static row => row.Made.Texture),
                [() => ignore(textures.Contents.Settled(published ? toSeq(_read.Keys).Strict() : [], toSeq(made[true]).Strict(), published ? _observed : []))]));
        }, finished);
}
