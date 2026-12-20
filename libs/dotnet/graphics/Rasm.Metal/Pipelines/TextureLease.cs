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

    public IMTLTexture Reading(IMTLCommandQueue? queue = null)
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
        private readonly Atom<(int Prior, int Current, Seq<IMTLCommandQueue> Readers, bool Reusable)> _state = Atom((0, 1, Seq<IMTLCommandQueue>(), true));

        internal bool Acquire()
            => _state.Swap(static state => state.Current is > 0 and < int.MaxValue
                ? state with { Prior = state.Current, Current = state.Current + 1 }
                : state with { Prior = 0 }).Prior > 0;

        internal void Release()
            => ignore(_state.Swap(static state => state with { Prior = state.Current, Current = state.Current - 1 })
                is { Prior: 1, Readers: var readers, Reusable: var reusable } && returned is not null
                ? readers.IsEmpty ? returned(texture, reusable) : Drained(readers, reusable, returned)
                : unit);

        internal Option<IMTLTexture> Reading(IMTLCommandQueue? queue)
            => _state.Swap(state => queue switch {
                null => state with { Reusable = false },
                { } known when state.Current > 0 && returned is not null && !state.Readers.Exists(reader => reader.Handle == known.Handle)
                    => state with { Readers = state.Readers.Add(known) },
                _ => state,
            }).Current > 0 ? Some(texture) : None;

        private Unit Drained(Seq<IMTLCommandQueue> readers, bool reusable, Func<IMTLTexture, bool, Unit> complete) {
            int pending = readers.Count;
            int missed = reusable ? 0 : 1;
            return readers.Iter(queue => {
                int signaled = 0;
                Fin<Unit> submitted = Try.lift(() => {
                    using IMTLCommandBuffer marker = queue.CommandBuffer() ?? throw new ObjectDisposedException(nameof(IMTLCommandQueue));
                    marker.AddCompletedHandler(_ => Signal());
                    marker.Commit();
                    return unit;
                }).Run();
                if (submitted.IsFail) {
                    Volatile.Write(ref missed, 1);
                    Signal();
                }

                void Signal() {
                    if (Interlocked.Exchange(ref signaled, 1) is 0)
                        _ = Settled();
                }
            });

            Unit Settled() => Interlocked.Decrement(ref pending) is 0 ? complete(texture, Volatile.Read(ref missed) is 0) : unit;
        }
    }
}
