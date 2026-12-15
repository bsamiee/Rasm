# [TRZ2016]

Empty string written to a string table, call `Delete`.

## [01]-[REPORTS]

```csharp
doc.Strings.SetString("Rasm", "Owner", "");
```

## [02]-[KEEPS]

```csharp
doc.Strings.Delete("Rasm", "Owner");

doc.Strings.SetString("Rasm", "Owner", owner);
```
