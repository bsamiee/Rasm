using System.Collections.Generic;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CommandResources(TexturePool textures, Action finished) {
    private readonly Dictionary<TextureKey, IMTLTexture> _held = [];
    private readonly Dictionary<TextureKey, CachedTexture> _made = [];
    private readonly List<(SpareShape Shape, IMTLResource Resource)> _transient = [];
    private readonly List<IDisposable> _owners = [];
    private HashMap<UInt128, UInt128> _observed;
    private LanguageExt.HashSet<NativeHandle> _lent;
    private int _released;

    internal Unit Observe(HashMap<UInt128, UInt128> stamps) {
        _observed += stamps;
        return unit;
    }

    internal Unit Lent(Seq<IMTLTexture> textures) => ignore(_lent = _lent.TryAddRange(textures.Map(static texture => texture.Handle)));

    internal T Hold<T>(T owner) where T : IDisposable {
        _owners.Add(owner);
        return owner;
    }

    internal Option<IMTLTexture> Found(TextureKey key)
        => Optional(_made.GetValueOrDefault(key)).Map(static made => made.Texture)
            || Optional(_held.GetValueOrDefault(key)) || textures.Held(key).Map(texture => _held[key] = texture);

    internal IMTLTexture Made(TextureKey key, IMTLTexture texture, Seq<TextureKey> ancestors = default, HashMap<UInt128, UInt128> stamps = default)
        => (_made[key] = new CachedTexture(texture, ancestors, stamps)).Texture;

    internal Fin<IMTLTexture> Texture(PixelExtent extent, int channels, TargetKind kind)
        => TexturePool.WithImage(extent, channels, MTLStorageMode.Private, Texture, kind);

    internal Fin<IMTLTexture> Texture(MTLTextureDescriptor descriptor) => Rented(SpareShape.Of(descriptor), () => textures.Allocated(descriptor));

    internal Fin<IMTLBuffer> Buffer(nuint length) => Rented(new SpareShape(length), () => textures.Private(length));

    private Fin<T> Rented<T>(SpareShape shape, Func<Fin<T>> made) where T : class, IMTLResource
        => textures.Spare<T>(shape).Match(Some: Fin.Succ, None: made).Map(resource => {
            _transient.Add((shape, resource));
            return resource;
        });

    internal Unit Release(bool published) {
        return Interlocked.Exchange(ref _released, 1) is 0 ? Released() : unit;

        Unit Released() {
            Seq<Fin<Unit>> releases = toSeq(_owners).Map(static owner => Try.lift(owner.Dispose).Run()).Strict();
            _owners.Clear();
            Fin<Unit> cache = Try.lift(() => textures.Released(_held.Keys, published ? _made : [], published ? _transient : [],
                published ? [] : _made.Values.Select(static made => made.Texture).Concat(_transient.Select(static rented => rented.Resource)),
                published ? _observed : default, _lent)).Run();
            return releases.Add(cache).Add(Try.lift(finished).Run()).Traverse(identity).As().Map(static _ => unit).ThrowIfFail();
        }
    }
}
