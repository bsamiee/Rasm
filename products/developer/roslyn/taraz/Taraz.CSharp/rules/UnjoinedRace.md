# [TRZ1034]

`Task.WhenAny` and `awaitAny` return at their first result, so cancel and await each branch before releasing a resource it uses.

Branches held in a local and read after the race count as joined. Operations called on the resource itself stay silent, as its release ends them.

## [01]-[REPORTS]

```csharp
static async Task Copied(Func<Stream, Task> copy, TimeSpan limit) {
    using MemoryStream stream = new();
    await Task.WhenAny(copy(stream), Task.Delay(limit));
}
```

## [02]-[KEEPS]

```csharp
static async Task Copied(Func<Stream, CancellationToken, Task> copy, TimeSpan limit) {
    using MemoryStream stream = new();
    using CancellationTokenSource source = new();
    Task copying = copy(stream, source.Token);
    await Task.WhenAny(copying, Task.Delay(limit));
    await source.CancelAsync();
    await copying;
}
```
