# [API]

Holds members of the LanguageExt packages by scope where a call needs a fact beyond name and signature.

## [01]-[RESULTS_AND_ERRORS]

| [INDEX] | [MEMBER]                                           | [FACT]                                                          |
| :-----: | :------------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `Fin.Match(Succ, Fail)`                            | Success first, and `Validation.Match(Fail, Succ)` failure first |
|  [02]   | `FinExtensions.Partition()`                        | Evaluated `Fin` values split without a stop                     |
|  [03]   | `FinExtensions.Succs()`, `Fails()`                 | One side of that split                                          |
|  [04]   | `FinGuardExtensions.ToFin(Guard<Error, Unit>)`     | Guard outside a query                                           |
|  [05]   | `ApplicativeExtensions.Apply(tuple, f)`            | Arities 2 to 10                                                 |
|  [06]   | `IOptional`                                        | `IsSome` and `IsNone` of a boxed `Option<A>`                    |
|  [07]   | `Error.Many(Seq<Error>)`                           | `ManyErrors` from a collection                                  |
|  [08]   | `Error.Head`, `Tail`, `Count`, `AsIterable()`      | Accumulated failures, one for a single error                    |
|  [09]   | `Error.ToErrorException()`, `Throw<R>()`           | Error as the exception a host expects                           |
|  [10]   | `Errors.SequenceEmpty`, `SinkFull`, `SourceClosed` | Failures the stream and collection members raise                |

- `Error.New(string, Exception)` takes an argument typed as `Exception`, and a derived one is ambiguous with `Error.New(string, Error)` until cast
- `IO.lift` rethrows cancellation during execution, and a token-aware boundary captures it before the lift

## [02]-[RECOVERY]

`Fallible<E, F>` extensions serve every failing type, and each `Catch` selector (code, `Error` value, predicate) pairs with a value, an `Error`, or a `K<F, A>`:

| [INDEX] | [MEMBER]                          | [RESULT]                                              |
| :-----: | :-------------------------------- | :---------------------------------------------------- |
|  [01]   | `Catch(Func<Error, Error>)`       | Another failure, still failed                         |
|  [02]   | `Catch(Func<Error, A>)`           | Value under `Applicative<F>`                          |
|  [03]   | `CatchIO(Func<Error, K<IO, A>>)`  | Recovery into `IO` under `MonadIO<M>`                 |
|  [04]   | `PartitionFallible(Seq<K<M, A>>)` | `K<M, (Seq<Error> Fails, Seq<A> Succs)>`, fails first |
|  [05]   | `Succs(…)`, `Fails(…)`            | One side of that pair inside `M`                      |

- Receivers of the partition members are `Seq`, `Lst`, `Set`, `HashSet`, `Iterable`, `IEnumerable`, and any `K<F, K<M, A>>`
- `FallibleExtensionsE` holds the same members over a failure type `E`

## [03]-[DEFERRED_EFFECTS]

| [INDEX] | [MEMBER]                                       | [FACT]                                                     |
| :-----: | :--------------------------------------------- | :--------------------------------------------------------- |
|  [01]   | `IO.liftVAsync(Func<EnvIO, ValueTask<A>>)`     | `ValueTask` thunk with its token                           |
|  [02]   | `IO.Bracket(Use, Catch, Fin)`                  | `Catch` receives the `Error` alone, and `Fin` the resource |
|  [03]   | `IO.RetryWhile(Schedule, Func<Error, bool>)`   | Retry of one error class, `RetryUntil` beside it           |
|  [04]   | `IO.Fork(Option<TimeSpan>)`                    | Handle with its own timeout                                |
|  [05]   | `Eff.local(Func<Outer, Inner>, Eff<Inner, A>)` | Effect under another runtime                               |
|  [06]   | `Eff.localCancel(Eff<RT, A>)`                  | Cancellation source of one scope                           |
|  [07]   | `Eff.getState<RT>()`                           | Runtime and `EnvIO` together                               |
|  [08]   | `EffExtensions.RunIO(K<Eff, A>)`               | `Eff` lowered to `IO`                                      |

## [04]-[SCHEDULE]

Sources of delays and the transformers over them:

| [INDEX] | [MEMBER]                                   | [DELAYS]                                         |
| :-----: | :----------------------------------------- | :----------------------------------------------- |
|  [01]   | `linear(seed, factor)`, `fibonacci(seed)`  | Arithmetic and Fibonacci growth                  |
|  [02]   | `fixedInterval(Duration)`                  | Wall-clock cadence net of work time              |
|  [03]   | `windowed(Duration)`                       | Next window boundary                             |
|  [04]   | `upto(Duration)`                           | Run until a wall-clock deadline                  |
|  [05]   | `secondOfMinute`, `hourOfDay`, `dayOfWeek` | Calendar cadence                                 |
|  [06]   | `TimeSeries(Seq<Duration>)`                | Explicit delays                                  |
|  [07]   | `decorrelate(factor)`                      | Jitter that separates parallel callers           |
|  [08]   | `maxCumulativeDelay(Duration)`             | Stop once the total crosses its budget           |
|  [09]   | `resetAfter(Duration)`                     | Restart at that crossing                         |
|  [10]   | `intersperse(Schedule)`                    | Second policy between steps                      |
|  [11]   | `NoDelayOnFirst`, `RepeatForever`          | Built-in transformers                            |
|  [12]   | `Transform(Func<Schedule, Schedule>)`      | Transformer from a function                      |
|  [13]   | `a + b`, `Interleave(Schedule)`            | Second schedule after the first, or step by step |
|  [14]   | `Run() -> Iterable<Duration>`              | Delays as values                                 |

Wall-clock constructors take a `Func<DateTime>?` clock, and the composition root passes the one its `TimeProvider` supplies.

## [05]-[TRANSFORMERS]

`FinT<M, A>` lifts through one overload per source (`Fin<A>`, `K<M, A>`, `K<M, Fin<A>>`), and `liftIO` takes `IO<A>` and `IO<Fin<A>>`:
- Queries bind `FinT`, `K<M, B>`, `Fin<B>`, and `Pure<B>` directly, and a `Fail<Error>` step takes an explicit lift
- `runFin` is the wrapped `K<M, Fin<A>>`

`Writer<W, A>` accumulates monoidal output beside a value, where a `Seq<A>` output is an append-only log and an `Error` output a warning channel:

| [INDEX] | [MEMBER]                 | [EFFECT]                                            |
| :-----: | :----------------------- | :-------------------------------------------------- |
|  [01]   | `write(value, item)`     | Value and output together                           |
|  [02]   | `Listen()`, `Listens(f)` | Output returned as a value a later step branches on |
|  [03]   | `Censor(f)`              | Output rewritten from outside                       |
|  [04]   | `pass(writer)`           | Output rewritten by a function the step returns     |
|  [05]   | `Tell<W>`                | Literal that binds inside any `Writable<M, W>` body |

Writers that can fail stack `WriterT<W, Fin, A>`.

## [06]-[COLLECTIONS]

`HashMap<EqK, K, V>` takes `EqK : Eq<K>` for key equality, and `EqStringOrdinal` and `EqInt` in `LanguageExt.ClassInstances` supply it without assembly scanning:

| [INDEX] | [MEMBER]                                          | [FACT]                                                                      |
| :-----: | :------------------------------------------------ | :-------------------------------------------------------------------------- |
|  [01]   | `HashMap.Find(K, Some, None)`                     | Lookup and fold in one call                                                 |
|  [02]   | `HashMap.AddOrUpdate(K, Func<V, V>, Func<V>)`     | Function updates a present key, factory fills a miss                        |
|  [03]   | `HashMap.Union(pairs, WhenMatched)`               | Merge with a collision rule                                                 |
|  [04]   | `HashMap.ToTrackingHashMap()`                     | Map with a change log                                                       |
|  [05]   | `Seq.Init`, `Tails`, `Inits`                      | All but the last, every suffix, every prefix                                |
|  [06]   | `Seq.Intersperse(A)`                              | Separator between elements                                                  |
|  [07]   | `FoldMap(Func<A, B>)`                             | Monoidal aggregation                                                        |
|  [08]   | `FoldMaybe(S, Func<S, A, Option<S>>)`             | Step decides the stop and keeps the last state                              |
|  [09]   | `FoldWhileM`, `FoldUntilM`                        | Monadic step with the predicate of the pure forms                           |
|  [10]   | `FoldT`, `FoldWhileT`, `FoldUntilT`               | One pass over `K<T, K<U, A>>`                                               |
|  [11]   | `FoldableExtensions.At(Index)`                    | `None` past either end, a negative `int` throwing on its `Index` conversion |
|  [12]   | `IterableExtensions.AsIterable(IAsyncEnumerable)` | Lazy view over an async source                                              |

`TrackingHashMap<K, V>` logs each key change in `Changes` since its last `Snapshot()`, which clears the log and keeps the entries, and `ToHashMap()` drops the log.

## [07]-[STATE]

| [INDEX] | [MEMBER]                                         | [FACT]                                                  |
| :-----: | :----------------------------------------------- | :------------------------------------------------------ |
|  [01]   | `Atom(A, Func<A, bool>)`                         | `Option<Atom<A>>`, `None` for a refused initial value   |
|  [02]   | `Atom.SwapIO(f)`, `ValueIO`                      | Same operations as an `IO`                              |
|  [03]   | `Atom.Change`                                    | Event per accepted swap                                 |
|  [04]   | `AtomHashMap.Swap(f)`                            | `f` receives a `TrackingHashMap` with its change log    |
|  [05]   | `AtomHashMap.AddOrUpdateRange`, `RemoveRange`    | One commit per bulk write                               |
|  [06]   | `AtomHashMap.FilterInPlace`, `MapInPlace`        | Narrow or reshape in place                              |
|  [07]   | `AtomHashMap.FindOrMaybeAdd(K, Func<Option<V>>)` | Insert only when the factory gives a value              |
|  [08]   | `AtomHashMap.Change`                             | One `HashMapPatch` (`From`, `To`, `Changes`) per commit |
|  [09]   | `Lens.fst`, `snd`, `tuple`                       | Lenses over tuple elements                              |
|  [10]   | `Seq<A>.headOrNone`, `lastOrNone`                | Lenses over the first and last element                  |
|  [11]   | `memo(IEnumerable<A>)`                           | `toSeq` over the source                                 |
|  [12]   | `Memo.Reset()`                                   | Cleared value, recomputed at the next read              |

`AtomHashMap.SwapKey` commits one key, and an `Atom<HashMap<K, V>>` contends on the whole map.

## [08]-[DERIVING]

`Deriving.*` interfaces implement a trait for a wrapper through its `Transform` and `CoTransform`:
- `LanguageExt.Deriving` is a static class, and a derivation reads `Deriving.Monad<Supertype, Subtype>` without a `using` (CS0138)
- `Deriving.Readable<Supertype, Env, Subtype>` places `Subtype` last, and `Stateful`, `Writable`, and `MonadT` place it second
- `Deriving.Fallible<E, Supertype, Subtype>` puts the failure type first
- `Deriving.Foldable` leaves `FoldStep` and `FoldStepBack` to the wrapper, and `Deriving.Alternative` leaves `Empty` (CS0535)
- `Deriving.MonadUnliftIO` supplies the `ToIO`, bracket, timeout, repeat, and retry members

## [09]-[DOMAIN_TRAITS]

`LanguageExt.Traits.Domain` names the operations a refined type supports:

| [INDEX] | [TRAIT]                         | [OPERATIONS]                           |
| :-----: | :------------------------------ | :------------------------------------- |
|  [01]   | `DomainType<SELF, REPR>`        | `From` and `FromUnsafe` in, `To()` out |
|  [02]   | `Identifier<SELF>`              | Equality                               |
|  [03]   | `VectorSpace<SELF, SCALAR>`     | Addition and scalar multiplication     |
|  [04]   | `Amount<SELF, SCALAR>`          | Vector space with order                |
|  [05]   | `Locus<SELF, DISTANCE, SCALAR>` | Position over a distance type          |

## [10]-[JSON]

`LanguageExt.Json` supplies `OptionConverterFactory` and `SeqConverterFactory` for `JsonSerializerOptions.Converters`:
- `Option<A>` writes its value or `null`, reads `null` as `None`, and rejects nested options
- Option values serialize as `object`, and a declared converter or polymorphic `A` takes a typed converter
- `Seq<A>` writes an array and reads `null` as empty, and `Lst` and `HashMap` have no converter
- Factories close converter types by reflection, and a Native AOT program declares its own converters
