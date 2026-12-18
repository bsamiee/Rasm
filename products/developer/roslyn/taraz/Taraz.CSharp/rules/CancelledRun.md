# [TRZ1037]

`RunSafe` and `RunSafeAsync` run the error handler in the supplied environment. Cancelling its token can interrupt the handler before it returns a `Fin`.

When a test cancels a source or checks that it was cancelled, keep the observation outside the scope that uses its token. This applies to linked tokens too. An effect can also return `Errors.Cancelled` while its environment stays live.

## [01]-[REPORTS]

```csharp
using CancellationTokenSource stop = new();
using EnvIO scope = EnvIO.New(token: stop.Token);
IO<int> read = IO.lift(() => { stop.Cancel(); return 1; });
Assert.True((await read.RunSafeAsync(scope)).Match(Succ: static _ => Errors.None, Fail: static error => error).Is(Errors.Cancelled));
```

## [02]-[KEEPS]

```csharp
using CancellationTokenSource stop = new();
IO<int> read = IO.lift(() => { stop.Cancel(); return 1; });
Fin<int> result = await IO.liftVAsync(() => read.RunAsync(stop.Token)).RunSafeAsync();
Assert.True(result.Match(Succ: static _ => Errors.None, Fail: static error => error).Is(Errors.Cancelled));
```
