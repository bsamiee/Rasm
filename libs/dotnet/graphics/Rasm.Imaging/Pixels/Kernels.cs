using System.Numerics;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IKernel<TSource, TResult> where TSource : unmanaged where TResult : unmanaged {
    public TResult Invoke(TSource source);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Kernels {
    private const int ElementsPerThread = 1 << 16;

    extension<TSource>(ReadOnlySpan<TSource> source) where TSource : unmanaged {
        public unsafe void Into<TResult, TKernel>(Span<TResult> destination, TKernel kernel) where TResult : unmanaged where TKernel : struct, IKernel<TSource, TResult> {
            fixed (TSource* from = source)
            fixed (TResult* into = destination[..source.Length])
                ParallelHelper.For(0, source.Length, new Pass<TSource, TResult, TKernel>(from, into, kernel), ElementsPerThread);
        }
    }

    public static void Lane<TAlpha>(ReadOnlySpan<Vector4> pixels, int component, Span<float> samples) where TAlpha : struct, IKernel<Vector4, Vector4>
        => pixels.Into(samples, new Component<TAlpha>(component));

    public static IO<Unit> Banded<TItem, TResource>(TItem[] items, IO<TResource> opened, Func<TResource, TItem, Fin<Unit>> step)
        => IO.liftAsync(environment => Task.WhenAll(items.Chunk(1 + (items.Length / Environment.ProcessorCount)).Select(band => Task.Run(() =>
                opened.Bind(held => IO.lift(Fin<Unit> (running) => band
                    .Select(item => running.Token.IsCancellationRequested ? Errors.Cancelled : step(held, item))
                    .FirstOrDefault(static outcome => outcome.IsFail, unit))).Bracket().RunSafe(environment), environment.Token))))
            .Bind(static outcomes => IO.lift(outcomes.FirstOrDefault(static outcome => outcome.IsFail, unit)));

    public static IO<Unit> Ordered(int count, Action<int, ArrayPoolBufferWriter<byte>> produce, Func<int, ArrayPoolBufferWriter<byte>, CancellationToken, ValueTask<Fin<Unit>>> commit)
        => (from opened in toSeq(Range(0, int.Clamp(count, 1, 2 * Environment.ProcessorCount))).TraverseM(static _ => use(static () => new ArrayPoolBufferWriter<byte>())).As()
            let writers = opened.ToArray()
            from outcome in IO.liftVAsync(environment => Enumerable.Range(0, count).Chunk(writers.Length).ToAsyncEnumerable()
                .SelectMany(wave => {
                    _ = Parallel.For(0, wave.Length, slot => {
                        writers[slot].Clear();
                        produce(wave[slot], writers[slot]);
                    });
                    return wave;
                })
                .Select((index, token) => commit(index, writers[index % writers.Length], token))
                .FirstOrDefaultAsync(static outcome => outcome.IsFail, unit, environment.Token))
            from committed in IO.lift(outcome)
            select committed).Bracket();

    private readonly struct Component<TAlpha>(int component) : IKernel<Vector4, float> where TAlpha : struct, IKernel<Vector4, Vector4> {
        public float Invoke(Vector4 source) => default(TAlpha).Invoke(source)[component];
    }

    private readonly unsafe struct Pass<TSource, TResult, TKernel>(TSource* source, TResult* destination, TKernel kernel) : IAction
        where TSource : unmanaged where TResult : unmanaged where TKernel : struct, IKernel<TSource, TResult> {
        public void Invoke(int i) => destination[i] = kernel.Invoke(source[i]);
    }
}

// --- [ALPHA] ---------------------------------------------------------------------------

internal readonly struct Straight : IKernel<Vector4, Vector4> {
    public Vector4 Invoke(Vector4 source) => source;
}

internal readonly struct Associated : IKernel<Vector4, Vector4> {
    public Vector4 Invoke(Vector4 source) => source * Weight(source);

    internal static Vector4 Weight(Vector4 pixel) {
        Vector4 alpha = new(new Vector3(pixel.W), 1f);
        return Vector4.ConditionalSelect(Vector4.GreaterThan(alpha, Vector4.Zero) & Vector4.LessThan(alpha, Vector4.One), alpha, Vector4.One);
    }
}

internal readonly struct Unassociated : IKernel<Vector4, Vector4> {
    public Vector4 Invoke(Vector4 source) => source / Associated.Weight(source);
}

internal readonly struct Opaque : IKernel<Vector4, Vector3> {
    public Vector3 Invoke(Vector4 source) => default(Associated).Invoke(source).AsVector3();
}
