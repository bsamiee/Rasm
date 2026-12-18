# [TRZ2029]

Use `InUse` to test whether a definition has references. Pass the same lookup level for top-level, nested, or definition references.

## [01]-[REPORTS]

```csharp
bool placed = definition.GetReferences(0).Length > 0;
bool nested = definition.GetReferences(1).Any();
```

## [02]-[KEEPS]

```csharp
bool placed = definition.InUse(0);
int placements = definition.GetReferences(0).Length;
```
