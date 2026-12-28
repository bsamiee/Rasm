using System.Collections.Generic;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CommandResources(TexturePool textures, Action finished) {
    private readonly Dictionary<TextureKey, TextureLease> _read = [];
    private readonly Dictionary<TextureKey, CachedTexture> _made = [];
    private readonly System.Collections.Generic.HashSet<NativeHandle> _own = [];
    private readonly List<IDisposable> _owners = [];
    private HashMap<UInt128, UInt128> _observed;
    private bool _released;

    internal Unit Observe(HashMap<UInt128, UInt128> stamps) {
        _observed += stamps;
        return unit;
    }

    internal Unit Lent(Seq<IMTLTexture> lent) => textures.Lent(lent.Map(static texture => texture.Handle).Filter(_own.Contains));

    internal T Hold<T>(T owner) where T : IDisposable {
        ignore(Keep(owner));
        return owner;
    }

    internal Unit Keep(IDisposable owner) {
        lock (_owners)
            return _released ? fun(owner.Dispose)() : fun(() => _owners.Add(owner))();
    }

    // --- [CONTENT]

    internal Option<IMTLTexture> Found(TextureKey key)
        => Optional(_made.GetValueOrDefault(key)).Map(static made => made.Texture.Texture)
            || Optional(_read.GetValueOrDefault(key)).Map(static held => held.Texture)
            || textures.Contents.Found(key).Map(found => Rented(_read[key] = found));

    internal IMTLTexture Made(TextureKey key, TextureLease texture, Seq<TextureKey> ancestors = default, HashMap<UInt128, UInt128> stamps = default) {
        _made[key] = new CachedTexture(texture, ancestors, stamps);
        return Own(texture);
    }

    // --- [SCRATCH]

    internal Fin<IMTLTexture> Texture(PixelExtent extent, int channels, TargetKind kind) => textures.Leased(extent, channels, kind).Map(Rented);

    internal Fin<IMTLTexture> Texture(MTLTextureDescriptor descriptor) => textures.Leased(descriptor).Map(Rented);

    internal Fin<IMTLBuffer> Buffer(nuint length) => textures.Leased(length).Map(lease => Hold(lease).Buffer);

    private IMTLTexture Rented(TextureLease lease) => Own(Hold(lease));

    private IMTLTexture Own(TextureLease lease) {
        _ = _own.Add(lease.Texture.Handle);
        return lease.Texture;
    }

    // --- [CLEANUP]

    internal Unit Release(bool published) {
        bool ended;
        lock (_owners)
            (ended, _released) = (_released, true);
        return ended ? unit : Released(published);
    }

    private Unit Released(bool published) {
        Seq<Fin<Unit>> releases = toSeq(_owners).Map(static owner => Try.lift(owner.Dispose).Run()).Strict();
        Fin<Unit> settled = Try.lift(() => published
            ? textures.Contents.Settled(toSeq(_read.Keys).Strict(), toSeq(_made).Map(static made => (made.Key, made.Value)).Strict(), _observed)
            : toSeq(_made.Values).Iter(static made => made.Texture.Dispose())).Run();
        return releases.Add(settled).Add(Try.lift(finished).Run()).Traverse(identity).As().Map(static _ => unit).ThrowIfFail();
    }
}
