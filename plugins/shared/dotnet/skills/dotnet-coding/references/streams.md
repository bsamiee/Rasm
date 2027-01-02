# [STREAMS]

Covers values that arrive over time and the process that owns a shared value, from the observable model to the entity registry.

## [01]-[OPERATORS]

Streams hold transformations alone, and effects run where the host reduces the final `Source<A>` through `FoldReduce`. Rx operators without a member of one name take these forms:

| [INDEX] | [RX_OPERATOR]         | [SOURCE_FORM]                                      |
| :-----: | :-------------------- | :------------------------------------------------- |
|  [01]   | `First`               | `Take(1).Last()`                                   |
|  [02]   | `Concat`, `StartWith` | `Combine`, with `Source.pure` for an initial value |
|  [03]   | `Scan`, `GroupBy`     | `FoldReduce` into a state or a keyed `HashMap`     |
|  [04]   | `CombineLatest`       | Rx operator over observables, then `Source.lift`   |
|  [05]   | `Throttle`, `Sample`  | Rx operator over observables, then `Source.lift`   |

- `Zip` pairs each value with one partner, and `CombineLatest` recomputes when either input invalidates a derived value
- `Source.merge` rejoins branches after each one maps its filtered values to a common type
- `Subject<T>` stands at a callback boundary no dedicated source expresses

## [02]-[FAILURES]

`OnError` ends its stream and each downstream stream, and an expected failure stays a `Fin<A>` value per item, a stream keeping every outcome matching each one into its own list:

```csharp
internal static class Failures {
    public static IO<(Seq<Error> Fails, Seq<B> Succs)> Partitioned<A, B>(Func<A, Fin<B>> step, Source<A> items)
        => items.Map(step).FoldReduce(
            (Fails: Seq<Error>(), Succs: Seq<B>()),
            static (state, outcome) => outcome.Match(
                Succ: value => state with { Succs = state.Succs.Add(value) },
                Fail: error => state with { Fails = state.Fails.Add(error) }));
}
```

## [03]-[EVENTS]

Logic over successive events pairs each value with its successor and filters the pairs, in place of a mutable state machine:

```csharp
internal static class Transitions {
    extension<A>(Source<A> source) {
        public Source<(A Previous, A Current)> Paired => source.Zip(source.Skip(1)).Map(static pair => (pair.First, pair.Second));
    }
}
```

Pairing subscribes to its source twice, and each subscription observes values from its own start.

## [04]-[AGENTS]

Agents own one logical value that callers share: an inbox queues commands, and a fold over it handles them one at a time. The process replies after each command through a conduit the command holds, and an event persists before the next state replaces the last:

```csharp
internal sealed record Agent<S, C>(Conduit<(C Command, Conduit<Fin<S>, Fin<S>> Reply), (C Command, Conduit<Fin<S>, Fin<S>> Reply)> Inbox, ForkIO<S> Running) {
    public static IO<Agent<S, C>> Started<E>(Func<S, C, Fin<(E Event, S Next)>> decide, Func<E, IO<Unit>> persist, S initial)
        => from inbox in IO.lift(static () => Conduit.make(Buffer<(C Command, Conduit<Fin<S>, Fin<S>> Reply)>.Unbounded))
           from running in inbox.Reduce(initial, (state, request) => Handled(decide, persist, state, request).Map(Reduced.Continue)).Fork()
           select new Agent<S, C>(inbox, running);

    public IO<S> Sent(C command)
        => from reply in IO.lift(static () => Conduit.make(Buffer<Fin<S>>.Unbounded))
           from _ in Inbox.Post((command, reply))
           from outcome in reply.Source.Take(1).Last()
           from next in IO.lift(outcome)
           select next;

    private static IO<S> Handled<E>(
        Func<S, C, Fin<(E Event, S Next)>> decide, Func<E, IO<Unit>> persist, S state, (C Command, Conduit<Fin<S>, Fin<S>> Reply) request)
        => from outcome in (from step in IO.lift(decide(state, request.Command))
                            from _ in persist(step.Event)
                            select Fin.Succ(step.Next)) | @catch(static error => IO.pure(Fin.Fail<S>(error)))
           from _ in request.Reply.Post(outcome)
           select outcome.IfFail(state);
}
```

- `decide` is the pure transition, and its rejection or a persistence failure reaches the caller and keeps the state
- `Complete()` on the inbox ends the fold, and `Await` on `Running` yields its final state
- Each agent owns the smallest value with an invariant to protect, and work that reads no owned state runs outside the inbox
- States are immutable snapshots, as a mutable one changes outside the fold
- Agents serve one process, and ownership across processes takes an actor system

## [05]-[ENTITIES]

Rules that read state before they create an event need one agent per entity, as concurrent commands otherwise validate against one snapshot. An `AtomHashMap` registers the live agent per identity, and state loads outside its update:

```csharp
internal static class Registry {
    public static IO<Agent<S, C>> Found<K, S, C>(AtomHashMap<K, Agent<S, C>> live, Func<K, IO<Option<S>>> load, Func<S, IO<Agent<S, C>>> start, K key)
        => from held in IO.lift(() => live.Find(key))
           from agent in held.Match(Some: IO.pure, None: () => Registered(live, load, start, key))
           select agent;

    private static IO<Agent<S, C>> Registered<K, S, C>(AtomHashMap<K, Agent<S, C>> live, Func<K, IO<Option<S>>> load, Func<S, IO<Agent<S, C>>> start, K key)
        => from found in load(key)
           from state in IO.lift(found.ToFin(new Rejected.Missing<K>(key)))
           from started in start(state)
           from kept in IO.lift(() => live.FindOrAdd(key, started))
           from _ in unless(ReferenceEquals(kept, started), started.Inbox.Complete())
           select kept;
}
```

- `FindOrAdd` keeps one agent per key, and the agent it refused completes its inbox
- Updates on the registry rerun after a conflict, and a load inside one would repeat
- Resident agents load their state once and hold it until removed, and their lifecycle is part of the design
