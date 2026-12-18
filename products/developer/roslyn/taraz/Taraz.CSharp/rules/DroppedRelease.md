# [TRZ1031]

`BracketFail` drops registered releases on success, so close the scope of a resource nothing else holds with `Bracket()`.

Resources must come from a constructor inside the scope, and every read must yield a plain value. Returned, stored, or passed resources move to their next owner, which `BracketFail` serves.

## [01]-[REPORTS]

```csharp
static IO<long> Measured(int capacity) => use(() => new MemoryStream(capacity)).Map(static stream => stream.Length).BracketFail();
```

## [02]-[KEEPS]

```csharp
static IO<long> Measured(int capacity) => use(() => new MemoryStream(capacity)).Map(static stream => stream.Length).Bracket();
static IO<MemoryStream> Opened(Func<MemoryStream, IO<Unit>> fill) =>
    (from stream in use(static () => new MemoryStream()) from filled in fill(stream) select stream).BracketFail();
```
