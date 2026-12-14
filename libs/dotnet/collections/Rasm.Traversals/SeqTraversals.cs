using SuperLinq;

namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SeqTraversals {
    extension<A>(Seq<A> items) {

        // --- [EFFECTS]

        public IO<Seq<B>> MapM<B>(Func<A, IO<B>> step)
            => IO.liftVAsync(async env => toSeq(await items.ToAsyncEnumerable().Select((A item, CancellationToken _) => step(item).RunAsync(env)).ToArrayAsync()));

        public IO<S> FoldM<S>(S initial, Func<S, A, IO<S>> step)
            => IO.liftVAsync(env => items.ToAsyncEnumerable().AggregateAsync(initial, (state, item, _) => step(state, item).RunAsync(env)));

        // --- [OUTCOMES]

        public Fin<Seq<B>> MapM<B>(Func<A, Fin<B>> step)
            => items.AsEnumerable().Select(step).TakeUntil(static held => held.IsFail).ToArray() switch {
                [.., { IsFail: true } failed] => (Error)failed,
                var held => toSeq(System.Array.ConvertAll(held, static value => (B)value)),
            };

        public Option<Seq<B>> MapM<B>(Func<A, Option<B>> step)
            => items.AsEnumerable().Select(step).TakeUntil(static held => held.IsNone).ToArray() switch {
                [.., { IsNone: true }] => None,
                var held => toSeq(System.Array.ConvertAll(held, static value => (B)value)),
            };
    }
}
