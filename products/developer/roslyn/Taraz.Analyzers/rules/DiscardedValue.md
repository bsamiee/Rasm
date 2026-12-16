# [TRZ1029]

Value computed for `>>` to drop, delete the computation.

The left side can lose a pure calculation when `>>` keeps the right value. A `Unit` on the right can select a different overload that keeps the left value.

The bound right shift must belong to LanguageExt. A getter, an indexer, division or a user operator can have an effect or throw, even when the result goes unused.

## [01]-[REPORTS]

```csharp
static IO<string> Lifted(IO<string> next) => IO.pure(1) >> next;
static IO<string> Mapped(IO<int> first, IO<string> next) => first.Map(static value => value + 1) >> next;
```

## [02]-[KEEPS]

```csharp
static IO<int> Logged(IO<int> first, IO<Unit> log) => first.Map(static value => value + 1) >> log;
static IO<string> Effectful(IO<int> first, IO<string> next) => first >> next;
static IO<string> Read(IO<Cell> first, IO<string> next) => first.Map(static cell => cell.Value) >> next;
```
