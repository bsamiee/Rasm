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
            => items.FoldM(Seq<TResult>(), (results, item) => step(item).Map(results.Add)).As();

        public Option<Seq<TResult>> MapM<TResult>(Func<TItem, Option<TResult>> step)
            => items.FoldM(Seq<TResult>(), (results, item) => step(item).Map(results.Add)).As();
    }
}
