# [STREAMS]

Covers the `LanguageExt.Streaming` API from sources to pipes, with the buffer policies and their forking order.

## [01]-[SOURCES]

`Source.lift` accepts an `IObservable<A>`, `IEnumerable<A>`, `IAsyncEnumerable<A>`, or BCL `Channel<A>`, and a reduction subscribes to it:

```csharp
internal static class Sources {
    private static Action<string> onMessage = static _ => { };
    private static readonly Event<string> Messages = Event.from(ref onMessage);

    public static Source<A> Prefixed<A>(A initial, IObservable<A> changes) => Source.pure(initial).Combine(Source.lift(changes));
    public static IO<string> Next
        => from messages in Messages.Subscribe()
           from head in messages.Take(1).Last()
           select head;
}
```

- `Combine` subscribes to its second source after the first completes, and `Source.merge` joins sources that overlap
- `Event.from(ref Action<A>)` adds a callback to the delegate, `Subscribe()` receives later invocations, and disposing the `Event` detaches it
- Custom observables call `OnCompleted` to end a reduction, and return the `IDisposable` that owns their subscription

## [02]-[REDUCTION]

`FoldReduce` folds every value into one `IO<S>`, and the reducer of `ReduceIO` stops with `Reduced.DoneIO` or continues with `Reduced.ContinueIO`:

```csharp
internal static class Reductions {
    public static IO<int> Sum(Source<int> source) => source.FoldReduce(0, static (total, item) => total + item);
    public static IO<int> UntilZero(Source<int> source)
        => source.ReduceIO(0, static (total, item) => item switch { 0 => Reduced.DoneIO(total), _ => Reduced.ContinueIO(total + item) });
}
```

`Fold(f, seed)` stays a `Source<S>` that emits no state before its source ends, and `FoldWhile` and `FoldUntil` emit the state when their predicate turns.

## [03]-[CONDUITS]

`Conduit.make(Buffer<A>)` builds a `Sink<A>` and `Source<A>` pair, where `Post` writes, `Comap` adapts the input type, and `Complete()` closes the sink to later posts. Buffer policies decide what happens when production outpaces consumption:

| [INDEX] | [BUFFER]               | [BEHAVIOR]                                          |
| :-----: | :--------------------- | :-------------------------------------------------- |
|  [01]   | `Unbounded`            | Keeps every value                                   |
|  [02]   | `Bounded(n)`, `Single` | Holds `n` values or one, and `Post` waits when full |
|  [03]   | `Latest(seed)`         | Starts from the seed and keeps only the last value  |
|  [04]   | `Newest(n)`            | Keeps the last `n` values                           |

Bounded buffers need their consumer forked before the producer posts, as `Post` waits on a full buffer, and `Each` is the awaited loop of `languageext` [04.2]:

```csharp
internal static class Queues {
    public static IO<S> Drained<A, S>(Func<S, A, S> step, S initial, Buffer<A> buffer, Seq<A> items)
        => from queue in IO.lift(() => Conduit.make(buffer))
           from running in queue.Reduce(initial, (state, item) => Reduced.ContinueIO(step(state, item))).Fork()
           from _ in items.Each(queue.Post)
           from __ in queue.Complete()
           from kept in running.Await
           select kept;
}
```

- Unbounded and `Newest` buffers also serve a producer that posts and completes before the reduction starts
- `Sink.lift(Channel<A>)` posts to a channel another API owns

## [04]-[PIPES]

`ProducerT`, `PipeT`, and `ConsumerT` are streaming roles with explicit queues and exact sequencing. `|` fuses them into one `EffectT`, and its `Run()` returns the underlying `K<IO, A>`:

```csharp
internal static class Pipelines {
    public static IO<Unit> Copied<A, B>(Func<A, B> map, Func<B, IO<Unit>> write, Seq<A> items)
        => +(ProducerT.yieldAll<IO, A>(items)
            | PipeT.map<IO, A, B>(map)
            | ConsumerT.repeat(ConsumerT.awaiting<IO, B>().Bind(write))).Run();
}
```

`SinkT`, `SourceT`, and `ConduitT` lift sinks, sources, and conduits over another monad than `IO`.
