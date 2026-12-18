#nullable enable
using LanguageExt;
using LanguageExt.Traits;

namespace Taraz.Templates;

internal static class LanguageExtTemplates {
    [Rule("TRZ1036")]
    internal static Template[] WrappedAction() => [
        new((Action step) => IO.lift(step), (Action step) => IO.lift(Prelude.fun(step))),
    ];

    [Rule("TRZ1026")]
    internal static Template[] IndexedIter<F, A>() where F : Foldable<F> => [
        new((K<F, A> items, Action<A, int> step) => items.ToIterable().Iter(step),
            (K<F, A> items, Action<A, int> step) => items.Iter((index, item) => step(item, index)),
            (K<F, A> items, Action<A, int> step) => Foldable.iter((index, item) => step(item, index), items),
            (K<F, A> items, Action<A, int> step) => Prelude.iter((index, item) => step(item, index), items)),
        new((K<F, A> items, Action<int, A> step) => items.ToIterable().Iter((item, index) => step(index, item)),
            (K<F, A> items, Action<int, A> step) => items.Iter(step),
            (K<F, A> items, Action<int, A> step) => Foldable.iter(step, items),
            (K<F, A> items, Action<int, A> step) => Prelude.iter(step, items)),
    ];
}
