# [EFFECTS]

Covers keeping effects at the boundary, from isolating I/O around a pure core to running the composed effect at the host.

## [01]-[ISOLATION]

Effectful functions describe each read and write as an effect the host performs, and the deterministic computation sits in a pure function they call:

```csharp
internal static class Prompting {
    public static Eff<RT, Unit> Prompted<RT>(string question, Func<string, string> answer) where RT : Has<Eff<RT>, ConsoleIO>
        => from _ in Console<RT>.writeLine(question)
           from value in Console<RT>.readLine
           from __ in Console<RT>.writeLine(answer(value))
           select unit;
}
```

- Operations that change an argument and compute a result split into a pure calculation returning a tuple and one write
- `Map` runs whatever delegate it receives, and effects enter a pipeline as `IO` values through `Traverse`

## [02]-[INJECTION]

Pure rules take loaded data, and the workflow around them takes the effect that loads it. A test supplies `IO.pure` for that effect, and one `Func` or `IO` value replaces a one-method interface with its implementation, registration, and fake:

```csharp
internal static class Codes {
    public static IO<string> Known(IO<Set<string>> load, string code)
        => from codes in load
           from _ in guard<Error>(codes.Contains(code), () => new Rejected.Missing<string>(code))
           select code;
}
```

Runtime records hold capabilities many workflows read, with one `Has<Eff<RT>, T>` trait per capability:

```csharp
internal sealed record Clock(IO<Instant> Now);

internal sealed record AppRuntime(Clock Clock, ConsoleIO Console) : Has<Eff<AppRuntime>, Clock>, Has<Eff<AppRuntime>, ConsoleIO> {
    static K<Eff<AppRuntime>, Clock> Has<Eff<AppRuntime>, Clock>.Ask => Eff.runtime<AppRuntime>().Map(static rt => rt.Clock);
    static K<Eff<AppRuntime>, ConsoleIO> Has<Eff<AppRuntime>, ConsoleIO>.Ask => Eff.runtime<AppRuntime>().Map(static rt => rt.Console);
}

internal static class Stamps {
    public static Eff<RT, Instant> Now<RT>() where RT : Has<Eff<RT>, Clock> => RT.Ask.Bind(static clock => clock.Now).As();
}
```

## [03]-[DEFERRAL]

Arguments evaluate before their call, and an `IO<A>` argument runs only where its receiver binds it. `IO<A>` holds the function that creates a task, fallback and retry call that function again, and a `Task<A>` argument is already running:

```csharp
internal static class Deferred {
    public static IO<A> Fetched<A>(Func<CancellationToken, Task<A>> request) => IO.liftAsync(env => request(env.Token));
    public static IO<A> Preferred<A>(IO<bool> cached, IO<A> local, IO<A> remote) => +Monad.iff(cached, Then: local, Else: remote);
    public static Try<Uri> Target(string json)
        => from text in Try.lift(() => JsonSerializer.Deserialize<Dictionary<string, string>>(json)!["uri"])
           from target in Try.lift(() => new Uri(text))
           select target;
}
```

- `memo(Func<A>)` runs its function once and keeps the result
- `Try.lift(() => new Uri(value)).Run()` returns a `Fin<Uri>` with the URI or the error from `Error.New(exception)`
- Non-generic tasks adapt through `ToUnit()` into a `Task<Unit>`

## [04]-[ENVIRONMENT]

`Reader<Env, A>` and `ReaderT<Env, IO, A>` build a workflow before its environment exists, and the environment type is the smallest structure the workflow reads:

```csharp
internal sealed record Settings(string Target, Duration Timeout);
internal sealed record AppSettings(string Name, Settings Database);

internal static class Environments {
    public static readonly Reader<Settings, Duration> Timeout = Reader.asks<Settings, Duration>(static settings => settings.Timeout);
    public static Reader<Settings, A> Patient<A>(int factor, Reader<Settings, A> inner) => Reader.local(settings => settings with { Timeout = settings.Timeout * factor }, inner);
    public static ReaderT<Settings, IO, A> Connected<A>(Func<string, Duration, IO<A>> connect)
        => from settings in ReaderT.ask<IO, Settings>()
           from result in connect(settings.Target, settings.Timeout)
           select result;
    public static ReaderT<AppSettings, IO, A> FromApp<A>(ReaderT<Settings, IO, A> inner) => ReaderT.with(static (AppSettings app) => app.Database, inner);
}
```

`Run(env)` on a `ReaderT` returns `K<IO, A>`, and unary `+` narrows it to the `IO<A>` a host runs.

## [05]-[SCOPES]

`Bracket(Use:, Fin:)` attaches `Fin` through `Finally` on the effect `Use` returns, fitting a step a cancelled run can skip (a timing report). `use(<acquire>, <release>)` under `Bracket()` releases on every exit with `CancellationToken.None`, blocking on each release, so its release finishes synchronously.

```csharp
internal static class Scopes {
    public static IO<A> Timed<A>(TimeProvider time, Func<Duration, IO<Unit>> report, IO<A> work)
        => IO.lift(time.GetTimestamp).Bracket(
            Use: _ => work,
            Fin: start => report(time.GetElapsedTime(start).ToDuration()));

    public static IO<A> Transacted<A>(Func<DbConnection> open, Func<DbTransaction, IO<A>> work)
        => use(open, static connection => connection.Dispose()).Bind(connection => Committed(connection, work)).Bracket();

    private static IO<A> Committed<A>(DbConnection connection, Func<DbTransaction, IO<A>> work)
        => (from transaction in use(connection.BeginTransaction, static transaction => transaction.Dispose())
            from value in work(transaction)
            from _ in IO.lift(transaction.Commit)
            select value).Bracket();
}
```

- Commit follows successful work, a failure skips it, and disposal rolls the open transaction back
- `use(open)` alone registers `DisposeAsync` for a connection or transaction, which scope end blocks on, so each names its synchronous `Dispose`
- Nesting order decides what each scope surrounds, timing outside a connection scope measures acquisition and work
- `Finally` runs on success or failure under the same token. Cancellation can skip cleanup, and `IO.fail` ignores `Finally`

## [06]-[EXECUTION]

Traversal choice sets whether effects overlap, stop, or keep each failure, and creating every `IO` value starts none of them:

```csharp
internal sealed record Quote(string Provider, decimal Price);

internal static class Quotes {
    public static IO<Option<Quote>> Cheapest(Seq<IO<Quote>> requests)
        => requests.Traverse(identity).As().Map(static quotes => toSeq(quotes.OrderBy(static quote => quote.Price)).Head);
    public static IO<Seq<A>> InOrder<A>(Seq<IO<A>> requests)
        => IO.liftVAsync(async env => toSeq(await requests.ToAsyncEnumerable().Select((IO<A> request, CancellationToken _) => request.RunAsync(env)).ToArrayAsync(env.Token)));
    public static IO<Seq<Quote>> Bounded(int width, Seq<IO<Quote>> requests)
        => InOrder(toSeq(requests.Chunk(width)).Map(static chunk => toSeq(chunk).Traverse(identity).As())).Map(static chunks => chunks.Flatten());
    public static IO<(Seq<Error> Fails, Seq<Quote> Succs)> BestEffort(Seq<IO<Quote>> requests) => requests.Map(static request => request.Kind()).PartitionFallible().As();
}
```

- Tuple `Apply` overlaps operands of different types, and `Fork` with `Await` gives each one explicit control
- `Traverse` under `Option` and `Fin` turns a sequence of outcomes into one outcome, and the identity function swaps nested structures
- `Eff<RT, A>` exits through `RunAsync(rt)` as `Task<Fin<A>>` on an asynchronous host
- `ValueTask` values take one await, and `AsTask()` runs once before a second reader or a combinator awaiting more than once
