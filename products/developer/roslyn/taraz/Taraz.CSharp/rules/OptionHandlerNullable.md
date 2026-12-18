# [TRZ1009]

Read an `Option` as a nullable value through `ToNullable` or `ValueUnsafe`.

Converting `default(int)` to `int?` produces zero. Only a null fallback permits the nullable read.

## [01]-[REPORTS]

```csharp
internal static int? Count(Option<int> value) => value.IsSome ? (int)value : null;
```

## [02]-[KEEPS]

```csharp
internal static int Count(Option<int> value) => value.IsSome ? (int)value : default(int);
internal static int? Zero(Option<int> value) => value.IsSome ? (int?)value : default(int);
```
