# [TRZ1029]

Value computed for `>>` to drop, delete the computation.

Left sides can lose a pure calculation when `>>` keeps the right value. `Unit` right operands can select an overload keeping the left value.

Bound right shifts must belong to LanguageExt. Getters, indexers, division, and user operators can have an effect or throw, even with an unused result.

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
