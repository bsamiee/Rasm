# [TRZ1009]

`Option` turned to a nullable by hand, call `ToNullable`.

## [01]-[REPORTS]

```csharp
internal static int? Count(Option<int> value) => value.IsSome ? (int)value : null;
```

## [02]-[KEEPS]

```csharp
internal static int Count(Option<int> value) => value.IsSome ? (int)value : default(int);
```
