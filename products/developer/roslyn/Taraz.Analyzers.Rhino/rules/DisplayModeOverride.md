# [TRZ2007]

`SetDisplayModeOverride` result read, call it as a statement.

## [01]-[REPORTS]

```csharp
static bool Shaded(ObjectAttributes attributes, DisplayModeDescription mode) => attributes.SetDisplayModeOverride(mode);
```

## [02]-[KEEPS]

```csharp
static void Shaded(ObjectAttributes attributes, DisplayModeDescription mode) => attributes.SetDisplayModeOverride(mode);
```
