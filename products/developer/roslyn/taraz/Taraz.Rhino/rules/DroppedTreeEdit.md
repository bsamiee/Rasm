# [TRZ2303]

Result of an immutable tree edit dropped, use the result. Calls with an `out` argument that later code reads stay silent.

## [01]-[REPORTS]

```csharp
twig.Add(item);
```

## [02]-[KEEPS]

```csharp
twig = twig.Add(item);
```
