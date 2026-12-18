# [TRZ1033]

`Resources` keeps one release per acquired value, so a second release registered under `unit` or another struct without fields never runs.

Single registrations inside their own `Bracket()` keep their release. Acquire `new object()` to give each release its own key.

## [01]-[REPORTS]

```csharp
static IO<Unit> Restored(IO<Unit> begin, IO<Unit> end) => use(begin, _ => end);
```

## [02]-[KEEPS]

```csharp
static IO<Unit> Restored(IO<Unit> begin, IO<Unit> end) => begin.Bind(_ => use(static () => new object(), _ => end)).Map(static _ => unit);
static IO<int> Scoped(IO<Unit> begin, IO<Unit> end, IO<int> work) => use(begin, _ => end).Bind(_ => work).Bracket();
```
