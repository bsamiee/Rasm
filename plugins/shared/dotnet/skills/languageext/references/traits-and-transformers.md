# [TRAITS_AND_TRANSFORMERS]

Covers trait encoding, transformer stacks, and the wrappers over them, from higher kinds to derivation.

## [01]-[HIGHER_KINDS]

Static abstract members let a constraint describe operations that belong to a type, and generic code calls them through the type parameter without boxing. `Semigroup<A>` declares an associative `Combine` with its `+`, and `Monoid<A>` adds the identity `Empty`. Types another library owns enter through a small owned wrapper:

```csharp
internal sealed record Total<A>(A Value) : Monoid<Total<A>> where A : INumber<A> {
    public static Total<A> Empty => new(A.Zero);
    public Total<A> Combine(Total<A> other) => new(Value + other.Value);
}

internal static class Monoids {
    public static A Summed<A>(Seq<A> items) where A : INumber<A> => items.FoldMap(static item => new Total<A>(item)).Value;
}
```

Traits over `SELF` alone cannot change an element type, as C# cannot pass `Option` itself as a parameter `F`. `K<F, A>` encodes `F<A>`, and `Map` becomes `K<F, B> Map<A, B>(Func<A, B> f, K<F, A> ma)`, replacing `A` and keeping `F`.

## [02]-[WITNESSES]

Generic data types hold the shape, and a non-generic type of one name, the witness, implements the traits:

```csharp
internal sealed record Outcome<A>(Seq<string> Notes, A Value) : K<Outcome, A>;

internal sealed class Outcome : Functor<Outcome> {
    public static K<Outcome, B> Map<A, B>(Func<A, B> f, K<Outcome, A> ma) => ma.As() switch { (var notes, var value) => new Outcome<B>(notes, f(value)) };
}

internal static class Outcomes {
    extension<A>(K<Outcome, A> outcome) {
        public Outcome<A> As() => (Outcome<A>)outcome;
    }
}
```

- `As` holds the one downcast, valid while one concrete type derives from `K<Outcome, A>`
- Types with a witness gain `Map` and every other extension on the constraint, and results stay `K<F, B>` until one `.As()`
- `K<T, K<F, A>>` gives operations over nested constructors one general form, and an owned type composes with every library type

## [03]-[FOLDABLES]

`Foldable<T>` witnesses implement `FoldStep` and `FoldStepBack` and receive every other member as a `static virtual` default:
- Steps return `Fold<A, S>.Loop` with state, next value, and a continuation, or `Fold<A, S>.Done` with the final state
- `Exists`, `ForAll`, `At`, and `IsEmpty` stop at the value that decides them
- Witnesses override a default their representation answers faster, with equal results, order, and empty behavior
- Generic functions constrain `Foldable<T>` and keep those overrides, which an `IEnumerable<A>` view loses

## [04]-[APPLICATIVES]

`Map` supplies the first argument of a multi-argument function inside the context, and each `Apply` supplies the next from an independent value:

```csharp
internal static class Independent {
    public static K<F, A> Summed<F, A>(K<F, A> left, K<F, A> right) where F : Applicative<F> where A : INumber<A> => (left, right).Apply(static (first, second) => first + second);
}
```

Queries over the same values run in order and stop at the first failure, and an applicative states that its operands are independent: `IO` overlaps asynchronous operands, and `Fin` joins every error.

## [05]-[TRAVERSABLES]

`Traverse` transforms each value with an effect and swaps the structures (`(A -> F<B>) -> T<A> -> F<T<B>>`), and the behavior that joins results comes from `F` alone:

| [INDEX] | [APPLICATIVE]       | [BEHAVIOR]                                                   |
| :-----: | :------------------ | :----------------------------------------------------------- |
|  [01]   | `Option`            | Any `None` makes the whole result `None`                     |
|  [02]   | `Fin`, `Validation` | Every failure is collected, `TraverseM` stops at the first   |
|  [03]   | `IO`                | Element effects overlap, and one failure fails the traversal |

- `values.Traverse(identity).As()` swaps a concrete `Seq<Option<A>>`, as C# converts it to no nested `K`
- Types with more than one case traverse the case that holds a value, and lift the others unchanged with `F.Pure`
- Member `Traverse` returns `K<F, Seq<B>>`, and one `.As()` narrows the outer type

```csharp
internal static class OutcomeTraversal {
    extension<A>(Outcome<A> outcome) {
        public K<F, Outcome<B>> Traverse<F, B>(Func<A, K<F, B>> f) where F : Applicative<F> => f(outcome.Value).Map(value => new Outcome<B>(outcome.Notes, value));
    }
}
```

## [06]-[MONADS]

`Bind` passes the value of one computation to the function that returns the next, and each monad adds its own behavior between the steps:

| [INDEX] | [MONAD]                      | [BEHAVIOR]                                                      |
| :-----: | :--------------------------- | :-------------------------------------------------------------- |
|  [01]   | `Option<A>`, `Either<L, R>`  | Continues from `Some` or `Right`, passes the other case through |
|  [02]   | `Fin<A>`, `Validation<F, A>` | Stops on `Fail`, and `Apply` joins both failures with `+`       |
|  [03]   | `Iterable<A>`, `Seq<A>`      | Nested iteration, an empty collection ends its branch           |
|  [04]   | `Reader<Env, A>`             | Runs both stages with the same environment                      |
|  [05]   | `Writer<W, A>`               | Threads the accumulated output to the next stage                |
|  [06]   | `State<S, A>`                | Runs the next stage with the state the previous one returned    |
|  [07]   | `IO<A>`, `Try<A>`            | Stays deferred until it runs                                    |

`FunctorLaw<F>.validate(fa)`, `ApplicativeLaw<F>.validate()`, and `MonadLaw<F>.validate()` return `Validation<Error, Unit>` for a custom witness with one accumulated `Error` per broken equation, and the monad check compares `Monad.recur` with `Bind`.

## [07]-[TRANSFORMERS]

`Bind` continues in one higher-kinded type, and a transformer joins a second monad to it through `MonadT<T, M>` and `Lift`. Queries over `OptionT` and `FinT` bind an inner `IO` directly:

```csharp
internal static class Stacks {
    public static FinT<IO, B> Checked<A, B>(Func<A, Fin<B>> check, IO<A> load)
        => from item in FinT.liftIO<IO, A>(load)
           from valid in FinT.lift<IO, B>(check(item))
           select valid;
    public static IO<A> Lowered<A>(FinT<IO, A> stack) => +stack.runFin >> IO.lift;
    public static ReaderT<decimal, OptionT<IO>, decimal> Priced(Option<int> count, IO<decimal> price)
        => from rate in ReaderT.ask<OptionT<IO>, decimal>()
           from units in ReaderT.lift<decimal, OptionT<IO>, int>(OptionT.lift<IO, int>(count))
           from each in ReaderT.liftIO<decimal, OptionT<IO>, decimal>(price)
           select units * each * rate;
    public static Fin<Option<A>> Exit<A>(decimal rate, ReaderT<decimal, OptionT<IO>, A> priced) => priced.Run(rate).As().Run().As().RunSafe();
}
```

- `Lowered` moves a rejection from `Fin` onto the `IO` failure channel with its `Error`
- `Exit` runs layers from the outside in: `Run(rate)` yields `K<OptionT<IO>, A>`, the next `Run()` `K<IO, Option<A>>`, and `RunSafe` `Fin<Option<A>>`
- `IO` is the innermost monad of its stack, and `liftIO` passes an action through every layer
- `MonadIO<M>` constrains generic code to a stack holding `IO`

## [08]-[READERS]

`Readable<M, Env>` reads an environment in `Reader`, `ReaderT`, `Eff`, and any wrapper, and a function constrains only the capabilities it uses:

```csharp
internal static class Access {
    public static K<M, Unit> Require<M, P>(P permission) where M : Readable<M, Set<P>>, Monad<M>, Fallible<M>
        => from held in Readable.ask<M, Set<P>>()
           from _ in unless(held.Contains(permission), M.Fail<Unit>(new Rejected.Missing<P>(permission)))
           select unit;
}
```

- `local(f, ma)` maps the environment for `ma` alone under one type, and `ReaderT.with` maps an outer environment to another type
- Lifting `Validation<F, A>` into `ReaderT` gives validators an environment

## [09]-[STATE_AND_WRITER]

`StateT<S, M, A>` runs each computation with the state the previous one returned, and `OptionT` below it stops the workflow when nothing remains:

```csharp
internal static class Pools {
    public static StateT<Seq<A>, OptionT<IO>, A> Taken<A>()
        => from pool in StateT.get<OptionT<IO>, Seq<A>>()
           from item in OptionT.lift<IO, A>(pool.Head)
           from _ in StateT.put<OptionT<IO>, Seq<A>>(pool.Tail)
           select item;
}
```

- `StateT.gets(f)` reads a projection, and `Stateful.local` restores the state after its computation
- State holds what later steps read, and rules stay pure functions over it
- `WriterT<W, M, A>` threads its output through every `Bind`, and `tell` alone combines it
- `RWST<R, W, S, M, A>` implements `Readable`, `Writable`, and `Stateful` in one layer

## [10]-[WRAPPERS]

Wrappers hide a stack behind one type, and each `Deriving` trait exposes a capability through `Transform` and `CoTransform`:

```csharp
internal sealed record App<A>(ReaderT<Uri, IO, A> Stack) : K<App, A>;

internal sealed class App : Deriving.MonadIO<App, ReaderT<Uri, IO>>, Deriving.Readable<App, Uri, ReaderT<Uri, IO>> {
    public static K<ReaderT<Uri, IO>, A> Transform<A>(K<App, A> fa) => ((App<A>)fa).Stack;
    public static K<App, A> CoTransform<A>(K<ReaderT<Uri, IO>, A> fa) => new App<A>(fa.As());
}

internal static class Apps {
    extension<A>(K<App, A> app) {
        public App<A> As() => (App<A>)app;
        public IO<A> Run(Uri source) => +app.As().Stack.Run(source);
    }
}
```

- Workflows read the wrapper's operations, and its private stack changes without them
- `Deriving.MonadIO` needs a stack that implements `MonadIO`, and `StateT` implements `Maybe.MonadIO`, whose wrapper lifts through `StateT.liftIO`
- `Free<F, A>` joins wrappers over different stacks as cases one interpreter runs into `IO<A>`
- Stacks a profile shows as a bottleneck become one custom monad behind the same wrapper
