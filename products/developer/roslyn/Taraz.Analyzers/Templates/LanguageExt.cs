#nullable enable
using LanguageExt;
using LanguageExt.Traits;

namespace Taraz.Analyzers.Templates;

internal static class LanguageExtTemplates {
    [Rule("TRZ1026")]
    internal static Template[] IndexedIter<F, A>() where F : Foldable<F> => [
        new((K<F, A> items, Action<A, int> step) => items.ToIterable().Iter(step),
            (K<F, A> items, Action<A, int> step) => items.Iter((index, item) => step(item, index)),
            (K<F, A> items, Action<A, int> step) => Foldable.iter((index, item) => step(item, index), items),
            (K<F, A> items, Action<A, int> step) => Prelude.iter((index, item) => step(item, index), items)),
    ];
}
