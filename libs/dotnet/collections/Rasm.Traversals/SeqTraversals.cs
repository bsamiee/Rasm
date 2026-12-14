using SuperLinq;

namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SeqTraversals {
    extension<TItem>(Seq<TItem> items) {

        // --- [EFFECTS]

        public IO<Seq<TResult>> MapM<TResult>(Func<TItem, IO<TResult>> step)
            => IO.liftVAsync(async env => toSeq(await items.ToAsyncEnumerable().Select((TItem item, CancellationToken _) => step(item).RunAsync(env)).ToArrayAsync(env.Token).ConfigureAwait(false)));

        public IO<TState> FoldM<TState>(TState initial, Func<TState, TItem, IO<TState>> step)
            => IO.liftVAsync(env => items.ToAsyncEnumerable().AggregateAsync(initial, (state, item, _) => step(state, item).RunAsync(env), env.Token));

        // --- [OUTCOMES]

        public Fin<Seq<TResult>> MapM<TResult>(Func<TItem, Fin<TResult>> step)
            => items.AsEnumerable().Select(step).TakeUntil(static held => held.IsFail).ToArray() switch {
                [.., { IsFail: true } failed] => (Error)failed,
                var held => toSeq(System.Array.ConvertAll(held, static value => (TResult)value)),
            };

        public Option<Seq<TResult>> MapM<TResult>(Func<TItem, Option<TResult>> step)
            => items.AsEnumerable().Select(step).TakeUntil(static held => held.IsNone).ToArray() switch {
                [.., { IsNone: true }] => None,
                var held => toSeq(System.Array.ConvertAll(held, static value => (TResult)value)),
            };
    }
}
