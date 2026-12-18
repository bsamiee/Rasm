# [STATE]

Covers computations that depend on earlier inputs without mutating a value in place, from the transition shape to iteration forms.

## [01]-[TRANSITIONS]

Stateful functions take state as an input and return its successor beside their value (`S -> (A, S)`). `State<S, A>` wraps that function, `StateT<S, M, A>` adds an effect `M`, and one isolated transition stays a tuple-returning function:
- `State.pure` returns its state unchanged, `State.gets` reads a projection, `State.put` replaces the state, `State.modify` applies a function to it
- Query clauses forward the state in their order, and each clause receives the state its predecessor returned
- `Traverse` over a `Seq<A>` threads the state through each element
- `Stateful.local` restores the prior state after a nested computation

## [02]-[CACHE]

Caching lookups are transitions over the cache, and a fetch on the `IO` error channel leaves its caller with the original cache:

```csharp
internal static class Caches {
    public static StateT<HashMap<K, V>, IO, V> Cached<K, V>(Func<K, IO<V>> fetch, K key)
        => from cache in StateT.get<IO, HashMap<K, V>>()
           from value in cache.Find(key).Match(Some: IO.pure, None: () => fetch(key))
           from _ in StateT.put<IO, HashMap<K, V>>(cache.AddOrUpdate(key, value))
           select value;
}
```

- Dependent lookups bind in one query, and `Run(state)` returns `K<IO, (Value, State)>` with the final cache
- `IO` forked inside the transformer reads no state and writes none back

## [03]-[GENERATORS]

Random generators take their seed as state, and a run repeats under one seed the host chooses. Derived generators compose one primitive, and each bind consumes the seed the previous one returned:

```csharp
internal static class Generators {
    public static State<S, Seq<A>> Listed<S, A>(State<S, int> length, State<S, A> item)
        => from count in length
           from items in toSeq(Range(0, count)).Traverse(_ => item).As()
           select items;
    public static State<S, Option<A>> Sometimes<S, A>(State<S, bool> present, State<S, A> item)
        => from some in present
           from value in item
           select some ? Some(value) : None;
}
```

## [04]-[GENERALIZATION]

Traversals of a recursive union thread any state through its leaves, and numbering is the traversal under a counter:

```csharp
internal closed record Tree<T> {
    internal sealed record Leaf(T Value) : Tree<T>;
    internal sealed record Branch(Tree<T> Left, Tree<T> Right) : Tree<T>;

    public State<S, Tree<R>> Traversed<S, R>(Func<T, State<S, R>> step)
        => this switch {
            Leaf { Value: var value } => step(value).Map(Tree<R> (mapped) => new Tree<R>.Leaf(mapped)),
            Branch { Left: var left, Right: var right } =>
                from first in left.Traversed(step)
                from second in right.Traversed(step)
                select (Tree<R>)new Tree<R>.Branch(first, second),
        };
    public Tree<(int Number, T Value)> Numbered => Traversed<int, (int, T)>(static value => new(count => ((count, value), count + 1))).Run(0).Value;
}
```

Parsers are transitions over unconsumed input, and `LanguageExt.Parsec` holds that form as `Parser<T>`.

## [05]-[ITERATION]

Iteration separates a transition, a stopping rule, and a consumer. A lazy `Generate` advances the state in constant stack, `First` keeps its final state, and `TakeUntil` keeps each state with the one ending the run. `Monad.recur` runs a transition with effects:

```csharp
using SuperLinq;

internal static class Iterations {
    public static S Final<S>(Func<S, bool> stop, Func<S, S> next, S state) => SuperEnumerable.Generate(state, next).First(stop);
    public static Seq<S> Trace<S>(Func<S, bool> stop, Func<S, S> next, S state) => toSeq(SuperEnumerable.Generate(state, next).TakeUntil(stop));
    public static IO<S> Run<S>(Func<S, bool> stop, Func<S, IO<S>> next, S state)
        => +Monad.recur<IO, S, S>(state, current => next(current).Map(after => stop(after) ? Next.Done<S, S>(after) : Next.Loop<S, S>(after)));
}
```

- For unbounded recursion, defer each recursive call and continuation with `Trampoline.More(() => …)` so control returns to the `Run()` loop
- In LanguageExt 5.0.0-beta-78.2, `Bind` resumes a `Pure` input recursively, so chains of `Map`, `Select` or `SelectMany` projections grow the stack
- States hold each fact their stopping rule reads, the last action and random outcome included
- `toSeq` keeps each state it read, and a transition reading input or randomness takes one `Seq` that every consumer shares
