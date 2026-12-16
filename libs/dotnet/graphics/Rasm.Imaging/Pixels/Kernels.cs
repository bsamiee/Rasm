using System.Collections.Concurrent;
using System.Numerics;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Traversals;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IKernel<TSource, TResult> where TSource : unmanaged where TResult : unmanaged {
    public TResult Invoke(TSource source);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Kernels {
    extension<TSource>(ReadOnlySpan<TSource> source) where TSource : unmanaged {
        public unsafe void Into<TResult, TKernel>(Span<TResult> destination, TKernel kernel) where TResult : unmanaged where TKernel : struct, IKernel<TSource, TResult> {
            fixed (TSource* from = source)
            fixed (TResult* into = destination[..source.Length])
                ParallelHelper.For(0, source.Length, new Pass<TSource, TResult, TKernel>(from, into, kernel), 1 << 16);
        }
    }

    public static IO<Unit> Banded<TItem, TResource>(TItem[] items, IO<TResource> opened, Func<TResource, TItem, Fin<Unit>> step)
        => IO.lift(() => Partitioner.Create(items, loadBalance: true).GetDynamicPartitions()).Bind(shared => {
            IO<Unit> worker = opened.Bind(held => IO.lift(Fin<Unit> (EnvIO running) => shared
                .Select(Fin<Unit> (TItem item) => running.Token.IsCancellationRequested ? Errors.Cancelled : step(held, item))
                .FirstOrDefault(static outcome => outcome.IsFail, unit))).Bracket();
            return IO.liftAsync(environment => Task.WhenAll(Enumerable.Range(0, int.Min(items.Length, Environment.ProcessorCount))
                    .Select(_ => Task.Run(Fin<Unit> () => worker.RunSafe(environment), environment.Token))))
                .Bind(outcomes => IO.lift(outcomes.FirstOrDefault(static outcome => outcome.IsFail, unit)));
        });

    public static IO<Unit> Ordered(int count, Action<int, ArrayPoolBufferWriter<byte>> produce, Func<int, ArrayPoolBufferWriter<byte>, CancellationToken, ValueTask<Fin<Unit>>> commit)
        => Ordered(
            count,
            use(static () => new ArrayPoolBufferWriter<byte>()),
            (index, writer) => {
                writer.Clear();
                produce(index, writer);
            },
            commit);

    public static IO<Unit> Ordered<TLane>(int count, IO<TLane> opened, Action<int, TLane> produce, Func<int, TLane, CancellationToken, ValueTask<Fin<Unit>>> commit)
        => count switch {
            0 => IO.pure(unit),
            _ => (from held in toSeq(Range(0, int.Min(count, 2 * Environment.ProcessorCount))).MapM(_ => opened)
                  let lanes = held.ToArray()
                  from outcome in IO.liftVAsync(environment => Enumerable.Sequence(0, count - 1, lanes.Length).ToAsyncEnumerable()
                      .SelectMany(first => {
                          int length = int.Min(lanes.Length, count - first);
                          _ = Parallel.For(0, length, new ParallelOptions { CancellationToken = environment.Token },
                              slot => produce(first + slot, lanes[slot]));
                          return Enumerable.Range(first, length);
                      })
                      .Select((index, token) => commit(index, lanes[index % lanes.Length], token))
                      .FirstOrDefaultAsync(static outcome => outcome.IsFail, unit, environment.Token))
                  from committed in IO.lift(outcome)
                  select committed).Bracket(),
        };

    private readonly unsafe struct Pass<TSource, TResult, TKernel>(TSource* source, TResult* destination, TKernel kernel) : IAction
        where TSource : unmanaged where TResult : unmanaged where TKernel : struct, IKernel<TSource, TResult> {
        public void Invoke(int i) => destination[i] = kernel.Invoke(source[i]);
    }
}

// --- [ALPHA] ---------------------------------------------------------------------------

internal readonly struct Associating : IKernel<Vector4, Vector4> {
    public Vector4 Invoke(Vector4 source) => source * new Vector4(new Vector3(source.W), 1f);
}

internal readonly struct Unassociating : IKernel<Vector4, Vector4> {
    public Vector4 Invoke(Vector4 source) {
        Vector4 alpha = new(new Vector3(source.W), 1f);
        return source / Vector4.ConditionalSelect(Vector4.Equals(alpha, Vector4.Zero), Vector4.One, alpha);
    }
}
