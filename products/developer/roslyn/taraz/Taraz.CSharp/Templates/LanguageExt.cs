#nullable enable
using LanguageExt;
using LanguageExt.Common;
using LanguageExt.Traits;

namespace Taraz.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LanguageExtTemplates {
    [Rule("TNET0816")]
    internal static Template[] WrappedAction() => [
        new((Action step) => IO.lift(step), (Action step) => IO.lift(Prelude.fun(step))),
        new((Action step) => Try.lift(step), (Action step) => Try.lift(Prelude.fun(step))),
        new((Action step) => Prelude.lift(step), (Action step) => Prelude.lift(Prelude.fun(step))),
        new((Option<Unit> option, Action step) => option.IfNone(step), (Option<Unit> option, Action step) => option.IfNone(Prelude.fun(step))),
        new((Fin<Unit> result, Action<Error> step) => result.IfFail(step), (Fin<Unit> result, Action<Error> step) => result.IfFail(Prelude.fun(step))),
    ];

    [Rule("TNET0816")]
    internal static Template[] WrappedAction<TLeft>() => [
        new((Either<TLeft, Unit> either, Action<TLeft> step) => either.IfLeft(step), (Either<TLeft, Unit> either, Action<TLeft> step) => either.IfLeft(Prelude.fun(step))),
    ];

    [Rule("TNET1002")]
    internal static Template[] IndexedIter<F, A>() where F : Foldable<F> => [
        new((K<F, A> items, Action<A, int> step) => items.ToIterable().Iter(step),
            (K<F, A> items, Action<A, int> step) => items.Iter((index, item) => step(item, index)),
            (K<F, A> items, Action<A, int> step) => Foldable.iter((index, item) => step(item, index), items),
            (K<F, A> items, Action<A, int> step) => Prelude.iter((index, item) => step(item, index), items),
            (K<F, A> items, Action<A, int> step) => F.Iter((index, item) => step(item, index), items)),
        new((K<F, A> items, Action<int, A> step) => items.ToIterable().Iter((item, index) => step(index, item)),
            (K<F, A> items, Action<int, A> step) => items.Iter(step),
            (K<F, A> items, Action<int, A> step) => Foldable.iter(step, items),
            (K<F, A> items, Action<int, A> step) => Prelude.iter(step, items),
            (K<F, A> items, Action<int, A> step) => F.Iter(step, items)),
    ];
}
