using System.Collections.Generic;
using System.ComponentModel;
using Metal;
using ObjCRuntime;
using Rasm.Imaging;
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
    private readonly Dictionary<UInt128, IMTLTexture> _opened = [];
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

    internal IMTLTexture Made(TextureKey key, TextureLease texture, Seq<TextureKey> ancestors, HashMap<UInt128, UInt128> stamps) => Made(key, new CachedTexture(texture, ancestors, stamps));

    [Description("A texture the CPU has filled, which is kept for reuse whatever becomes of these commands")]
    internal IMTLTexture Filled(TextureKey key, TextureLease texture) => Made(key, new CachedTexture(texture, [], []) { Filled = true });

    private IMTLTexture Made(TextureKey key, CachedTexture made) {
        _made[key] = made;
        return Own(made.Texture);
    }

    [Description("Cells of a volume that is opened as it is drawn, once for these commands and held until they end")]
    internal IO<IMTLTexture> Opened(KernelVolume.Deferred volume)
        => IO.lift(() => Optional(_opened.GetValueOrDefault(volume.Key))).Bind(held => held.Match(Some: IO.pure, None: () => volume.Opened.Bind(cells => IO.lift(() => cells is TextureLease lease
            ? Fin.Succ(_opened[volume.Key] = Hold(lease).Texture) : Fault.Of(ImagingReason.Unsupported, cells.GetType())))));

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
        Fin<Unit> settled = Try.lift(() => {
            Seq<(TextureKey Key, CachedTexture Made)> made = toSeq(_made).Map(static row => (row.Key, row.Value)).Strict();
            made.Filter(row => !published && !row.Made.Filled).Iter(static row => row.Made.Texture.Dispose());
            return textures.Contents.Settled(published ? toSeq(_read.Keys).Strict() : [], made.Filter(row => published || row.Made.Filled).Strict(), published ? _observed : []);
        }).Run();
        return releases.Add(settled).Add(Try.lift(finished).Run()).Traverse(identity).As().Map(static _ => unit).ThrowIfFail();
    }
}
