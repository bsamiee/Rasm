# [TRZ2203]

Eto or Rhino member with a Grasshopper 2 twin, call the twin.

## [01]-[REPORTS]

```csharp
internal static bool Copying(Keys keys) => keys.HasFlag(Keys.Control);
```

## [02]-[KEEPS]

```csharp
internal static bool Copying(Keys keys) => keys.HasCommand();
```
