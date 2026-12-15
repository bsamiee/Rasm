# [TRZ2032]

Settings getter throws on a missing key, call its `TryGet` form.

## [01]-[REPORTS]

```csharp
string unit = settings.GetString("unit");
```

## [02]-[KEEPS]

```csharp
string unit = settings.GetString("unit", "mm");
```
