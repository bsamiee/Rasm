# [TRZ1029]

Value computed for `>>` to drop, delete the computation.

A pure lift or a `Map` through a pure function on the left of `>>` builds a value the sequencing overload drops for its right operand. An effect on the left is left to review, as running it for its effect alone reads as right code.

## [01]-[REPORTS]

```csharp
static IO<string> Lifted(IO<string> next) => IO.pure(1) >> next;
static IO<string> Mapped(IO<int> first, IO<string> next) => first.Map(static value => value + 1) >> next;
```

## [02]-[KEEPS]

```csharp
static IO<int> Logged(IO<int> first, IO<Unit> log) => first.Map(static value => value + 1) >> log;
static IO<string> Effectful(IO<int> first, IO<string> next) => first >> next;
```
