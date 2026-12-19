using Metal;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Pipelines;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct TextureShape(PixelExtent Extent, MTLPixelFormat Format, MTLTextureUsage Usage);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class TextureLease : IDisposable {
    private Allocation? _allocation;

    internal TextureLease(IMTLTexture texture, TextureShape shape, Func<IMTLTexture, bool, Unit> returned) : this(texture, shape, new Allocation(texture, returned)) { }

    private TextureLease(IMTLTexture texture, TextureShape shape, Allocation allocation) => (Texture, Shape, _allocation) = (texture, shape, allocation);

    public IMTLTexture Texture { get; }
    public TextureShape Shape { get; }

    public static Fin<TextureLease> Lent(IMTLTexture texture)
        => PixelExtent.Validated((int)texture.Width, (int)texture.Height)
            .Map(extent => new TextureLease(texture, new TextureShape(extent, texture.PixelFormat, texture.Usage), new Allocation(texture)));

    public Option<TextureLease> Retain() => Optional(Volatile.Read(ref _allocation)).Filter(static held => held.Acquire()).Map(held => new TextureLease(Texture, Shape, held));

    public IMTLTexture Reading(IMTLCommandQueue queue)
        => Optional(Volatile.Read(ref _allocation)).Bind(held => held.Reading(queue))
            .IfNone(static () => throw new ObjectDisposedException(nameof(TextureLease)));

    public void Dispose() => Interlocked.Exchange(ref _allocation, value: null)?.Release();

    private sealed class Allocation(IMTLTexture texture, Func<IMTLTexture, bool, Unit>? returned = null) {
        private readonly Atom<(int Prior, int Current, Seq<IMTLCommandQueue> Readers)> _state = Atom((0, 1, Seq<IMTLCommandQueue>()));
        private int _pending;
        private int _missed;

        internal bool Acquire()
            => _state.Swap(static state => state.Current is > 0 and < int.MaxValue
                ? (state.Current, state.Current + 1, state.Readers)
                : (0, state.Current, state.Readers)).Prior > 0;

        internal void Release()
            => ignore(_state.Swap(static state => state.Current > 0 ? (state.Current, state.Current - 1, state.Readers) : (0, state.Current, state.Readers))
                is { Prior: 1, Readers: var readers } && returned is not null
                ? Drained(readers)
                : unit);

        internal Option<IMTLTexture> Reading(IMTLCommandQueue queue)
            => _state.Swap(state => state.Current > 0 && returned is not null && !state.Readers.Exists(reader => reader.Handle == queue.Handle)
                ? state with { Readers = state.Readers.Add(queue) }
                : state).Current > 0 ? Some(texture) : None;

        private Unit Drained(Seq<IMTLCommandQueue> readers) {
            Volatile.Write(ref _pending, readers.Count + 1);
            readers.Iter(queue => Optional(queue.CommandBuffer()).Match(
                Some: marker => {
                    using (marker) {
                        marker.AddCompletedHandler(_ => Settled());
                        marker.Commit();
                    }
                },
                None: () => {
                    Volatile.Write(ref _missed, 1);
                    ignore(Settled());
                }));
            return Settled();
        }

        private Unit Settled() => Interlocked.Decrement(ref _pending) is 0 && returned is { } complete ? complete(texture, Volatile.Read(ref _missed) is 0) : unit;
    }
}
