# [TRZ1032]

`Bracket` runs releases synchronously, so a `DisposeAsync` that awaits blocks its thread until release completes.

Declared or compiled `async` bodies establish that release awaits. Interfaces, reference assemblies, and types forwarding to another member stay silent.

## [01]-[REPORTS]

```csharp
sealed class Link : IDisposable, IAsyncDisposable {
    public void Dispose() { }
    public async ValueTask DisposeAsync() => await Task.Yield();
}
static IO<int> Sent(Func<Link, IO<int>> send) => use(static () => new Link()).Bind(send).Bracket();
```

## [02]-[KEEPS]

```csharp
static IO<int> Sent(Func<Link, CancellationToken, ValueTask<int>> send) => IO.liftVAsync(async env => {
    await using Link link = new();
    return await send(link, env.Token);
});
```
