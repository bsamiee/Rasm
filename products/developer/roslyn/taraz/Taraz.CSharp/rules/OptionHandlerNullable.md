# [TRZ1009]

Read an `Option` as a nullable value through `ToNullable` or `ValueUnsafe`.

`ValueUnsafe` sits in `LanguageExt.UnsafeValueAccess`. Files without that import receive the qualified static call.

Converting `default(int)` to `int?` produces zero. Only a null fallback permits the nullable read.

`Case` returns `object`, so a pattern over it compiles for a type the `Option` never holds. `Match`, `Map`, and `IfNone` keep the element type.

## [01]-[REPORTS]

```csharp
internal static int? Count(Option<int> value) => value.IsSome ? (int)value : null;
internal static string Shown(Option<int> value) => value.Case is int held ? $"{held}" : "none";
```

## [02]-[KEEPS]

```csharp
internal static int Count(Option<int> value) => value.IsSome ? (int)value : default(int);
internal static int? Zero(Option<int> value) => value.IsSome ? (int?)value : default(int);
```
