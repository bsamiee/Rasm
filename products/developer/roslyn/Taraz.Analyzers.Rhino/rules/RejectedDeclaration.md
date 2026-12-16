# [TRZ2309]

Declaration Grasshopper 2 rejects without an error, write the form it accepts.

## [01]-[REPORTS]

```csharp
[Merit(Merit.Fair)]
public static int Counted(string text) => text.Length;
```

## [02]-[KEEPS]

```csharp
[Merit(Merit.Fair)]
public static void Counted(string text, out int count) => count = text.Length;
```
