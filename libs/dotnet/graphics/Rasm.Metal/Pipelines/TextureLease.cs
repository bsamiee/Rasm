using Metal;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Pipelines;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct TextureShape(PixelExtent Extent, MTLPixelFormat Format, MTLTextureUsage Usage);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class TextureLease : IDisposable {
    private Allocation? _allocation;

    internal TextureLease(IMTLTexture texture, TextureShape shape, Func<IMTLTexture, bool, Unit>? returned = null) : this(texture, shape, new Allocation(texture, returned)) { }

    private TextureLease(IMTLTexture texture, TextureShape shape, Allocation allocation) => (Texture, Shape, _allocation) = (texture, shape, allocation);

    public IMTLTexture Texture { get; }
    public TextureShape Shape { get; }

    public static Fin<TextureLease> Lent(IMTLTexture texture)
        => PixelExtent.Validated((int)texture.Width, (int)texture.Height)
            .Map(extent => new TextureLease(texture, new TextureShape(extent, texture.PixelFormat, texture.Usage)));

    public Option<TextureLease> Retain() => Optional(Volatile.Read(ref _allocation)).Filter(static held => held.Acquire()).Map(held => new TextureLease(Texture, Shape, held));

    public IMTLTexture Reading(IMTLCommandQueue queue)
        => Optional(Volatile.Read(ref _allocation)).Bind(held => held.Reading(queue))
            .IfNone(static () => throw new ObjectDisposedException(nameof(TextureLease)));

    public IMTLTexture Reading(IMTLCommandBuffer command) {
        TextureLease reader = Retain().IfNone(static () => throw new ObjectDisposedException(nameof(TextureLease)));
        try {
            command.AddCompletedHandler(_ => reader.Dispose());
            return reader.Texture;
        } catch {
            reader.Dispose();
            throw;
        }
    }

    public void Dispose() => Interlocked.Exchange(ref _allocation, value: null)?.Release();

    private sealed class Allocation(IMTLTexture texture, Func<IMTLTexture, bool, Unit>? returned) {
        private readonly Atom<(int Prior, int Current, Seq<IMTLCommandQueue> Readers)> _state = Atom((0, 1, Seq<IMTLCommandQueue>()));

        internal bool Acquire()
            => _state.Swap(static state => state.Current is > 0 and < int.MaxValue
                ? (state.Current, state.Current + 1, state.Readers)
                : (0, state.Current, state.Readers)).Prior > 0;

        internal void Release()
            => ignore(_state.Swap(static state => (state.Current, state.Current - 1, state.Readers))
                is { Prior: 1, Readers: var readers } && returned is not null
                ? readers.IsEmpty ? returned(texture, true) : Drained(readers, returned)
                : unit);

        internal Option<IMTLTexture> Reading(IMTLCommandQueue queue)
            => _state.Swap(state => state.Current > 0 && returned is not null && !state.Readers.Exists(reader => reader.Handle == queue.Handle)
                ? state with { Readers = state.Readers.Add(queue) }
                : state).Current > 0 ? Some(texture) : None;

        private Unit Drained(Seq<IMTLCommandQueue> readers, Func<IMTLTexture, bool, Unit> complete) {
            int pending = readers.Count;
            int missed = 0;
            return readers.Iter(queue => Try.lift(() => {
                using IMTLCommandBuffer marker = queue.CommandBuffer() ?? throw new ObjectDisposedException(nameof(IMTLCommandQueue));
                marker.AddCompletedHandler(_ => Settled());
                marker.Commit();
                return unit;
            }).Run().IfFail(_ => {
                Volatile.Write(ref missed, 1);
                return Settled();
            }));

            Unit Settled() => Interlocked.Decrement(ref pending) is 0 ? complete(texture, Volatile.Read(ref missed) is 0) : unit;
        }
    }
}
