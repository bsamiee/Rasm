namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SeqEffects {
    extension<TItem>(Seq<TItem> items) {
        public IO<Seq<TResult>> MapM<TResult>(Func<TItem, IO<TResult>> step) => items.FoldM(Seq<TResult>(), (results, item) => step(item).Map(results.Add));

        public IO<TState> FoldM<TState>(TState initial, Func<TState, TItem, IO<TState>> step) => IO.lift(() => Foldable.foldM(step, initial, items).As()).Flatten();
    }
}
