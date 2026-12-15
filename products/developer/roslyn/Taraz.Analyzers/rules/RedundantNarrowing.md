# [TRZ1007]

Redundant `As` or downcast operator, delete the narrowing.

## [01]-[REPORTS]

```csharp
internal static Fin<int> Narrowed(Fin<int> value) => value.As();
```

## [02]-[KEEPS]

```csharp
internal static Option<int> Traited(K<Option, int> value) => value.As();
```
