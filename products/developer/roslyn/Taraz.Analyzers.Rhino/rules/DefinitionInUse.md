# [TRZ2029]

References listed to test whether a definition is in use, call `InUse`.

## [01]-[REPORTS]

```csharp
bool placed = definition.GetReferences(0).Length > 0;
```

## [02]-[KEEPS]

```csharp
int placements = definition.GetReferences(0).Length;
```
