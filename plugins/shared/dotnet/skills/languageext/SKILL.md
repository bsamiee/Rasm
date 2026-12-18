---
name: languageext
description: "Use when calling a LanguageExt member"
---

# [DOTNET_LANGUAGEEXT]

Covers result composition, deferred effects, traits, and shared state.

[REFERENCES]:
- [01]-[TRAITS_AND_TRANSFORMERS](references/traits-and-transformers.md): Trait encoding, transformer stacks, and the wrappers over them
- [02]-[STREAMS](references/streams.md): Stream API from sources to pipes, with the buffer policies and their forking order
- [03]-[API](references/api.md): Members whose name or signature leaves out a fact a call needs

Result, effect, and collection types come from `LanguageExt.Core`, host runtimes from `LanguageExt.Sys`, streams from `LanguageExt.Streaming`, and JSON converters from `LanguageExt.Json`. `using static LanguageExt.Prelude` brings constructors and module functions into scope, and its constructor functions (`Array`, `Seq`, `List`, `Map`, `HashMap`, `Set`) take the simple name of a same-named type in expression context, so a static member of that type is written with its namespace (`System.Array.Empty<T>()`, `LanguageExt.List.unfold`).

## [01]-[RESULT_TYPES]

Result types expose `Match` with one function per case, and `Match` on `IO` and `Eff` returns an effect:
- Implicit conversion from `A` and `Optional(x)` map `null` to `None`, and `Some(x)` wraps the value as given
- `ToNullable()` turns a value-element `Option` into `A?` at a host boundary, and `ValueUnsafe()` a reference-element one
- `left || right` evaluates the right `Option` only when the left is `None`, and `left | right` evaluates both
- `IfNone(Func<A>)` runs its computation only on `None`, and a `Match` returning one case unchanged is `IfNone` or `IfFail`
- `Case` returns the held value as `object?`, so typed reads go through `Map`, `Filter`, `IfNone`, or `Match`
- Values in the `None` slot of the module form `match` are CS0201
- `Fin` has no module form, and `match(fin, Succ:, Fail:)` and `ifFail(fin, f)` resolve to the `Eff` overloads (CS0411, CS0029)

Conversions are methods on the source type named for their target, and a conversion from `Option` takes the `Error` it lacks:

```csharp
internal static class Conversions {
    public static Fin<A> Required<K, A>(K key, Option<A> found) => found.ToFin(new Rejected.Missing<K>(key));
    public static Fin<A> Joined<A>(Validation<Error, A> form) => form.ToFin();
    public static Fin<A> Captured<A>(Func<A> call) => Try.lift(call).Run();
    public static Fin<A> Ran<A>(IO<A> effect) => effect.RunSafe();
}
```

- `ToOption` on a `Fin` drops the failure reason
- Result types are invariant, so `Fin<Circle>` is no `Fin<Shape>`, and a value bound for the base lifts as it (`Map<Shape>(static circle => circle)`)
- Independent `Fin` values join under tuple `Apply` or `Traverse` with every error, and `Bind` and `TraverseM` stop at the first

## [02]-[OPERATIONS]

`Map`, `Bind`, and `Filter` hold one meaning across `Option`, `Fin`, `Seq`, and `IO`, and LINQ spells them `Select`, `SelectMany`, and `Where`:
- `Map` and `Filter` on a `Seq` are lazy
- `Filter` on `Option` turns a failed predicate into `None`, and a `Fin` takes `guard`, as its failure needs an `Error`
- Side effects are bound `IO.lift` steps (`loaded.Bind(value => IO.lift(() => Shown(value)))`), and `Map`, `let`, and `select` hold pure bodies
- `Flatten` on the `ToSeq` of an `Option<Seq<A>>` yields the `Seq<A>`
- `Seq` has no `Pure`, and one element is `Seq(value)`
- `Map` takes a function on every container, and a step replacing the value is `Map(_ => value)`

Operators on `K<F, A>` state the same steps without names:

| [INDEX] | [OPERATOR] | [MEANING]                                             |
| :-----: | :--------- | :---------------------------------------------------- |
|  [01]   | `f * ma`   | `Map`, and a further `* mb` applies the next argument |
|  [02]   | `ma >> f`  | `Bind`                                                |
|  [03]   | `ma >> mb` | Sequence, keeping the second value                    |
|  [04]   | `ma \| mb` | First success, also over `@catch(…)`                  |
|  [05]   | `+ma`      | `As()` to the concrete type                           |
|  [06]   | `va & vb`  | Both `Validation` successes as `Seq<A>`, or all fails |

Operands of `|` and `+` name their tuple elements alike, as tuples with other element names fail operator resolution.

## [03]-[ERRORS]

Package errors are records under `Expected`, and `Errors` holds shared values for cancellation, timeout, closed resources, and parse failures:
- `Try` and `IO` use `Error.New(Exception)`. `OperationCanceledException` maps to `Errors.Cancelled` and `TimeoutException` to `Errors.TimedOut`
- `ErrorException` restores its error. `AggregateException` yields `Errors.None`, one error or `ManyErrors`. Other exceptions become `Exceptional`
- `Is`, `HasCode`, and `Catch(int)` compare nonzero codes across packages, and packages take distinct code ranges
- `Is` and value `Catch` compare the message of a code-0 error

```csharp
internal static class Classify {
    public static bool Retryable(Error error) => error.Is(Errors.TimedOut) || error.HasException<IOException>();
    public static int Rejections(Error error) => error.Filter<Rejected>().Count;
    public static Option<K> Absent<K>(Error error) => error.Filter<Rejected.Missing<K>>().Head is Rejected.Missing<K> missing ? Some(missing.Key) : None;
}
```

- `IsType<E>` tests and `Filter<E>` selects the `E` leaves of a `ManyErrors`, returning one leaf, a `ManyErrors` of leaves, or `Errors.None`
- Type patterns on an `Error` miss those leaves, and `Filter<E>().Head is E <case>` binds the first one to read its fields
- `Errors.None` holds no leaf, is its own `Head`, and fails that pattern
- Record parameters named `Inner` reuse `Expected.Inner` when typed `Option<Error>`, and any other type fails CS8866
- Classifiers stay out of `Inner`, and the record that wraps a cause is the one they find
- `Error` implements `Monoid<Error>`, and a custom failure type implements `Monoid<F>` before `Validation<F, A>` accumulates it

Recovery is a function from an error to the same result type, selected by code, value, or predicate:

```csharp
internal static class Recovery {
    public static IO<string> Read(string path)
        => IO.lift(() => File.ReadAllText(path)).Catch(static error => error.HasException<FileNotFoundException>(), _ => IO.fail<string>(new Rejected.Missing<string>(path)));
    public static IO<A> Cached<A>(IO<A> load, A cached) => +(load | @catch(static error => error.IsType<Rejected>(), _ => IO.pure(cached)));
    public static Fin<A> Defaulted<A>(Fin<A> value, Fin<A> fallback) => +value.Catch(Errors.TimedOut, _ => fallback);
}
```

- `Catch(<handler>)`, `CatchIO`, and `@catch(<handler>)` recover from every error
- `IO` values failed at construction run the instance `Catch` handler on every error, and `io | @catch(<predicate>, <handler>)` tests the predicate
- `Catch` receives the failure of every step in its receiver, and a `Catch` on the throwing call recovers that call alone
- `BindFail` returns either case, `MapFail` changes only the error, `BiMap` maps both sides, and `IfFail` returns a plain value

`guard` in a LINQ query raises its `Error` when its flag is false, `when` runs its effect on true, and `unless` on false:

```csharp
internal static class Guards {
    public static Fin<int> Even(string text)
        => from value in parseInt(text).ToFin(Errors.ParseError(text))
           from _ in guard<Error>(int.IsEvenInteger(value), () => new Rejected.Invalid<int>(value))
           select value;
}
```

- `guard<Error>` names the type argument, as an `Expected` subclass argument selects the generic overload `guard<E>(bool, E)`
- Effects chosen by a flag are `iff(<flag>, <then>, <else>)`, the flag a `bool` or an effect returning one, and `.As()` narrows the result
- `Monad.iff` takes an effect flag alone

## [04]-[EFFECTS]

`IO.lift` reads the return type of its thunk to select an overload:
- `Func<A>` defers the value, and `Func<Fin<A>>` turns a `Fail` into an `IO` failure
- `IO.lift(Fin<A>)` lifts an evaluated result, as `Fin<A>` has no `ToIO`, and a method group `IO.lift(Next)` over `Fin<A> Next()` binds too
- Branches lift once, with one `IO.lift` over a switch whose arms return a `Fin` or value

```csharp
internal static class Construction {
    public static IO<decimal> Refined(decimal value) => IO.lift(() => Positive<decimal>.From(value).Map(static valid => valid.To()));
    public static IO<string> Fetched(HttpClient client, Uri source) => IO.liftAsync(env => client.GetStringAsync(source, env.Token));
}
```

- `Run` and `RunAsync` throw an `Expected` error as an `ErrorException` and rethrow the exception an `Exceptional` error captured
- `EnvIO.New(token:)` is disposable and passes the cancellation token into `Run(env)`
- `RunSafe(env)` throws `OperationCanceledException` when it observes `env.Token` cancellation. `Try.lift` captures it at the host
- `Try.lift` and `IO.lift` wrap the one throwing call, as a throw from any call inside the thunk becomes the failure

### [04.1]-[RESOURCES]

`use(Func<A>)` acquires an `IDisposable` and registers it in the current resource scope.
- `use(Func<A>, Func<A, IO<Unit>>)` names the release step
- Apply `Bracket()` to the chain starting at acquisition to release its resources on success, failure or cancellation
- A `use` acquisition registers after it succeeds. If acquiring a later dependency can fail, register the earlier resource before that step
- Scope disposal runs each release synchronously with `CancellationToken.None`. A throwing release stops the remaining releases
- `use` registers `DisposeAsync` as the release of a value implementing `IAsyncDisposable`
- `Run` blocks the caller. An asynchronous release can deadlock if the `IO` loop awaits it on that thread’s synchronization context
- `BracketFail()` releases on failure or cancellation. On success the caller owns returned resources and registrations in the local scope are discarded
- Keep unsubscription, unlock, and restore actions in an always-released scope. Use a longer-lived `EnvIO` for registrations owned by a session
- `Finally` and `Bracket(Use:, Fin:)` run cleanup under their receiver's token, so cancelled and `IO.fail` receivers skip it
- Cleanup that must run and finishes synchronously takes `use(<acquire>, <release>)` under `Bracket()`
- Inside `IO.liftAsync`, use `await using` or await cleanup in `finally` with `CancellationToken.None` so cancellation cannot skip it

```csharp
internal static class Leases {
    public static IO<A> Queried<A>(Func<DbConnection> open, Func<DbConnection, IO<A>> query) => use(open, static connection => connection.Dispose()).Bind(query).Bracket();
    public static IO<A> Joined<A>(Func<string, DbConnection> open, Func<Seq<DbConnection>, IO<A>> query, Seq<string> sources)
        => sources.Each(source => use(() => open(source), static connection => connection.Dispose())).Bind(query).Bracket();
}
```

### [04.2]-[CONCURRENCY]

`Fork` starts the effect on one `TaskCreationOptions.LongRunning` thread and returns a `ForkIO` with `Await` and `Cancel`:
- `awaitAll` collects every value of a `Seq<IO<A>>`, and `awaitAny` returns the first
- `timeout(duration, effect)` fails the effect after the duration
- `Uninterruptible` runs its body without a token while its caller tests one before each step, so cancelled callers answer before bodies end
- Bodies that must end run through `RunAsync` on an `EnvIO` holding `CancellationToken.None`, inside one `IO.liftVAsync`
- `Traverse` under `IO` starts every element effect before awaiting any, and fails whole with one error
- `IO.liftAsync` effects overlap without a bound, and `IO.lift` effects run in order on the calling thread until the first failure
- `TraverseM` over a `Seq` builds a left-associated chain of `Bind` calls. For sequential `IO`, run each step in one awaited loop
- `PartitionFallible` runs every effect in order and returns `(Seq<Error> Fails, Seq<A> Succs)`, over elements typed `K<IO, A>`
- `ValidationT` over `IO` applies in order, and `FinT<IO>` `Apply` and `Traverse` overlap effects and join errors
- `AsyncSemaphore.EnterAsync()` under `use` serializes access to one resource, and host dispatchers supply thread affinity

```csharp
internal static class Loops {
    public static IO<Seq<B>> Each<A, B>(this Seq<A> items, Func<A, IO<B>> step)
        => IO.liftVAsync(async env => toSeq(await items.ToAsyncEnumerable().Select((A item, CancellationToken _) => step(item).RunAsync(env)).ToArrayAsync(env.Token)));
}

internal static class Concurrency {
    public static IO<Seq<B>> Bounded<A, B>(int width, Func<A, IO<B>> work, Seq<A> items)
        => toSeq(items.Chunk(width)).Each(chunk => toSeq(chunk).Traverse(work).As()).Map(static chunks => chunks.Flatten());
    public static IO<(Seq<Error> Fails, Seq<B> Succs)> BestEffort<A, B>(Func<A, IO<B>> work, Seq<A> items) => items.Map<K<IO, B>>(item => work(item)).PartitionFallible().As();
}
```

### [04.3]-[RECURSION]

`Monad.recur` loops a state with constant stack under every host operation, where `Next.Loop` continues and `Next.Done` finishes:
- `K<M, B>` results narrow with `.As()` or `+`
- `tail` marks the last bind continuation of a recursive `IO`, which then exits through `Run()` or `RunAsync()` alone
- `RunSafe()`, `Try()`, `Map`, or a later `Bind` after a tail call throws `NotSupportedException`
- `RepeatUntil(schedule, predicate)` polls one effect until its value passes, and `RepeatWhile` while it does

```csharp
internal static class Recursion {
    public static IO<S> Until<S>(Func<S, bool> done, Func<S, IO<S>> step, S initial)
        => +Monad.recur<IO, S, S>(initial, state => done(state) ? IO.pure(Next.Done<S, S>(state)) : step(state).Map(Next.Loop<S, S>));
    public static IO<Option<A>> Awaited<A>(Duration spacing, IO<Option<A>> read) => read.RepeatUntil(Schedule.spaced(spacing.ToTimeSpan()), static found => found.IsSome);
}
```

### [04.4]-[SCHEDULES]

`Schedule.spaced` and `Schedule.exponential` build delay sequences, and `recurs`, `repeat`, `jitter`, and `maxDelay` are `ScheduleTransformer` values that `|` and `&` apply to them:
- Between schedules, `|` takes the shorter delay and runs while either runs, and `&` takes the longer and stops when either stops
- Transformers passed alone apply to `Schedule.Forever`
- `Retry(Schedule)` reruns a failed effect, `Repeat(Schedule)` a successful one, and `Repeat(Schedule.recurs(n))` runs it `n` more times
- Delays are `LanguageExt.Duration`, converted implicitly from the `TimeSpan` of a NodaTime `ToTimeSpan()`

```csharp
internal static class Schedules {
    public static Schedule Backoff(Duration seed, Duration ceiling, int attempts)
        => Schedule.exponential(seed.ToTimeSpan()) | Schedule.maxDelay(ceiling.ToTimeSpan()) | Schedule.jitter() | Schedule.recurs(attempts);
}
```

### [04.5]-[RUNTIMES]

Runtime records implement `Has<Eff<RT>, T>` once per capability, and consumers generic over `RT` read it through `RT.Ask` or a module constrained on the trait:

```csharp
internal sealed record AppRuntime(ConsoleIO Console) : Has<Eff<AppRuntime>, ConsoleIO> {
    static K<Eff<AppRuntime>, ConsoleIO> Has<Eff<AppRuntime>, ConsoleIO>.Ask => Eff.runtime<AppRuntime>().Map(static rt => rt.Console);
}

internal static class Prompts {
    public static Eff<RT, string> Ask<RT>(string prompt) where RT : Has<Eff<RT>, ConsoleIO>
        => from _ in Console<RT>.writeLine(prompt)
           from line in Console<RT>.readLine
           select line;
}
```

- `Console<RT>` needs `ConsoleIO`, and `File<RT>` needs `FileIO` and `EncodingIO`
- `Run(rt)` returns `Fin<A>`, and `LanguageExt.Sys.Live.Runtime.New()` supplies the live host services

## [05]-[TRAITS_AND_TRANSFORMERS]

`K<F, A>` pairs the witness `F` for a type constructor with the element type `A`, and the witness is the concrete type without its last type argument (`Either<L, R>` implements `K<Either<L>, R>`):

```csharp
internal static class Generic {
    public static K<F, B> Doubled<F, B>(K<F, B> items) where F : Functor<F> where B : INumber<B> => items.Map(static item => item + item);
    public static Option<decimal> Optional(Option<decimal> item) => +Doubled(item);
    public static Seq<int> Sequence(Seq<int> items) => +Doubled(items);
}
```

- Extensions on the constraint are `Map`, `Bind`, the folds, `Exists`, `ForAll`, `At`, `Catch`, tuple `Apply`, and LINQ query syntax
- Calls on the witness are `F.Pure`, `F.Apply`, `F.Fail`, `F.Empty`, `F.Choose`, `T.Traverse`, and `T.TraverseM`
- Module functions taking the witness as a type argument are `Readable.ask`, `Stateful.get`, and `Writable.tell`
- `Fallible<F>` fixes the error type to `Error`
- `Reader<Env>`, `ReaderT<Env, M>`, and `Eff<RT>` implement `Readable`, and `State<S>` and `StateT<S, M>` implement `Stateful`

Transformers stack one concern over an inner monad `M`, and the wrapped representation decides what `Run` returns:

| [INDEX] | [TRANSFORMER]         | [HOLDS]                    |
| :-----: | :-------------------- | :------------------------- |
|  [01]   | `OptionT<M, A>`       | `K<M, Option<A>>`          |
|  [02]   | `FinT<M, A>`          | `K<M, Fin<A>>` as `runFin` |
|  [03]   | `ReaderT<Env, M, A>`  | `Func<Env, K<M, A>>`       |
|  [04]   | `StateT<S, M, A>`     | `Func<S, K<M, (A, S)>>`    |
|  [05]   | `WriterT<W, M, A>`    | `W` beside the value       |
|  [06]   | `ChronicleT<C, M, A>` | Value beside records `C`   |

- `lift` adds a layer to an evaluated value or inner `K<M, A>`, and `liftIO` passes an `IO<A>` through every layer to the `IO` at the bottom
- `ValidationT` serves errors that must accumulate inside an effect alone

## [06]-[COLLECTIONS]

Collections differ in order, lookup, and memoization:
- `toSeq` preserves a `Seq`, copies `Arr`, arrays and `ICollection<T>` inputs, and memoizes other enumerables as it reads them
- `Cons` and `Add` reuse unclaimed capacity, and branching from one version or exhausting capacity copies the array
- `Add` forces a lazy source, and `Count` consumes its remainder
- `AsSpan` views strict storage or copies lazy input, and `Strict()` keeps one copy for reuse
- `Lst<A>` is a balanced indexed tree with `O(log n)` reads and edits
- `Iterable<A>` reruns its source on each enumeration, and `AsIterableNE` returns `None` for an empty source
- `Range(from, count)` takes a count and implements `Foldable`
- `unfold` with an `Option<S>` step yields the initial state first, and an `Option<(A, S)>` step yields each emitted `A` alone
- `LanguageExt.HashSet<A>.TryAdd(value)` keeps an existing member, and `Add(value)` rejects a duplicate

Folds read state and value as separate arguments in their step, and as one `(State, Value)` tuple in their predicate:

```csharp
internal static class Folds {
    public static A WhileUnder<A>(A limit, Seq<A> values) where A : INumber<A> => values.FoldWhile(A.Zero, static (sum, value) => sum + value, pair => pair.State < limit);
    public static Option<int> Counted(Seq<string> texts) => +texts.FoldM(0, static (sum, text) => parseInt(text).Map(count => sum + count));
    public static Seq<(A Value, A Total)> Running<A>(Seq<A> values) where A : INumber<A>
        => values.Zip(values.Scan(A.Zero, static (sum, value) => sum + value).Tail, static (value, total) => (value, total)).Strict();
}
```

- `FoldWhile` stops when its predicate returns `false`, and `FoldUntil` when it returns `true`
- `FoldM` takes a step returning `K<M, S>` and stops at the first `None` or `Fail`
- `Scan` emits the seed first, one element more than its source, and its `Tail` zips onto the source as each element's running state
- `Choose` maps each element to an `Option<B>` and keeps the `Some` values, and `Somes` does the same for a `Seq<Option<A>>`
- `Partition` splits by a predicate, and `Zip` pairs into tuples named `First` and `Second`
- `At(index)`, `Head`, and `Last` are `Option<A>`, and `Tail` of an empty source is empty
- `At` on a `Seq` takes an `Index`, so a negative `int` throws in its conversion to `Index` before `At` runs, and `^n` counts from the end
- Indexed `Map` passes the item first and the index second, and `Choose` its index first

Forms the compiler rejects take another:

| [INDEX] | [FORM]                                                           | [CODE] | [REPLACEMENT]                          |
| :-----: | :--------------------------------------------------------------- | :----- | :------------------------------------- |
|  [01]   | `Contains`, `OfType` on a `Seq`                                  | CS0121 | `Exists`, `Choose` over a type pattern |
|  [02]   | Argument-free `Sum`, `Average` on a `Seq`                        | CS0121 | `Sum(selector)`, `Average(selector)`   |
|  [03]   | Argument-free `Max`, `Min` on a `Seq`                            | CS0121 | `Max(seed)`, `Max<Seq, A>()`           |
|  [04]   | `Scan` over `IEnumerable<A>` or `Lst<A>` under `using SuperLinq` | CS0121 | `Seq<A>` receiver                      |
|  [05]   | `Zip` result compared with unnamed tuples                        | CS9342 | Elements named `First` and `Second`    |
|  [06]   | `Seq<A>.Empty` in expression context                             | CS0119 | `Seq<A>()`, `[]` under a target type   |
|  [07]   | `Choose<B>(<parse>)`                                             | CS1061 | `Choose(<parse>)`, both types inferred |
|  [08]   | `Choose(x => x > 0 ? x : None)`                                  | CS1660 | `Filter`, or `Some(x)` in one branch   |

Sorting a `Seq` is LINQ `Order()` followed by `toSeq`.

## [07]-[LENSES_AND_SHARED_STATE]

`Lens<A, B>.New` takes a getter and a curried setter for a focus no record property states, and each lens is a static member beside its record:

```csharp
internal sealed record Extent(double Start, double End) {
    public static readonly Lens<Extent, double> Width = Lens<Extent, double>.New(static span => span.End - span.Start, static width => span => span with { End = span.Start + width });
    public static readonly Lens<Extent, double> HalfWidth = lens(Width, Lens<double, double>.New(static whole => whole / 2, static half => _ => half * 2));

    public Extent Grown(double margin) => HalfWidth.Update(half => half + margin, this);
}
```

`lens(outer, inner)` composes lenses, and a path of record properties is `with` at the edit.

Shared state changes through a pure function the type reruns on conflict:

```csharp
internal static class SharedState {
    public static int Capped(Atom<int> counter, int limit) => counter.SwapMaybe(count => Some(count + 1).Filter(next => next <= limit));
    public static Unit BumpOrStart(AtomHashMap<string, int> registry, string key) => registry.SwapKey(key, static count => count.Map(static held => held + 1) | Some(1));
    public static (decimal Source, decimal Target) Move(Ref<decimal> source, Ref<decimal> target, decimal amount)
        => atomic(() => (Source: swap(source, balance => balance - amount), Target: commute(target, balance => balance + amount)), Isolation.Serialisable);
}
```

- `Swap` returns the new value, and `SwapMaybe` keeps the state on `None` and returns the current value
- Next states derive from the transition argument, as a `Value` read before a separate `Swap` races each write
- Before-and-after pairs return from one `atomic` over a `Ref`
- `SwapKey(key, Func<V, V>)` updates a present key, and `SwapKey(key, Func<Option<V>, Option<V>>)` inserts, updates, and removes
- `FindOrAdd` factories can rerun after a conflict, and an acquired resource starts outside the factory
- `commute` applies its function inside the transaction and again at commit against the last committed value
- `Ref<A>` and CommunityToolkit.HighPerformance `Ref<T>` are ambiguous in a file importing both namespaces (CS0104)

Memoization differs in what holds the result:
- `memo(Func<A, B>)` holds each result behind a weak reference, and `memoUnsafe` for the life of the returned function
- `memo(Func<A>)` runs its thunk on the first `Value` read, and a throwing thunk stays unloaded for the next one
- `memoK` caches the construction of a `K<F, A>`, and a memoized `IO` runs its effect on every run
