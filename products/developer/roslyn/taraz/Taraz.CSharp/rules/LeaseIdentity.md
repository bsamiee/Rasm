# [TRZ1033]

`Resources` keeps one release per acquired value, found through the value's `Equals` and `GetHashCode`, so a second release registered under an equal value never runs. `unit` and other structs without fields equal every value of their type. Types with a `ContentEquality` row in an additional file named `MemberRoles.txt` or `MemberRoles.<name>.txt`, and types deriving from them, compare by content, so equal numbers, strings, collections or images share one registration, and a type whose hash disagrees with its equality corrupts the table.

Single registrations inside their own `Bracket()` keep their release, and a content-compared value is reported only beside another registration of its type in one `Bracket()`. Acquire `new object()` to give each release its own key.

## [01]-[REPORTS]

```csharp
static IO<Unit> Restored(IO<Unit> begin, IO<Unit> end) => use(begin, _ => end);
```

```csharp
static IO<nuint> Merged()
    => use(static () => new NSMutableDictionary()).Bind(static first => use(static () => new NSDictionary()).Map(second => first.Count + second.Count)).Bracket();
```

## [02]-[KEEPS]

```csharp
static IO<Unit> Restored(IO<Unit> begin, IO<Unit> end) => begin.Bind(_ => use(static () => new object(), _ => end)).Map(static _ => unit);
static IO<int> Scoped(IO<Unit> begin, IO<Unit> end, IO<int> work) => use(begin, _ => end).Bind(_ => work).Bracket();
```

```csharp
static IO<nuint> Counted() => use(static () => new NSMutableDictionary()).Map(static map => map.Count).Bracket();
```
