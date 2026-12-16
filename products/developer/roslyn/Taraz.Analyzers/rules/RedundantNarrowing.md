# [TRZ1007]

Redundant `As` or downcast operator, delete the narrowing.

An expression tree or a caller capturing source text can observe a narrowing even when its result type stays the same.

## [01]-[REPORTS]

```csharp
internal static Fin<int> Narrowed(Fin<int> value) => value.As();
```

## [02]-[KEEPS]

```csharp
internal static Option<int> Traited(K<Option, int> value) => value.As();
```
