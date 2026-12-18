# [TRZ2052]

Table indexes bounded by `ActiveCount`, on either side of the comparison. Deleted entries keep their index and `ActiveCount` leaves them out, so the loop misses the last entries once one is deleted. `Count` includes deleted entries.

## [01]-[REPORTS]

```csharp
for (int index = 0; index < doc.Layers.ActiveCount; index++) names.Add(doc.Layers[index].Name);
```

## [02]-[KEEPS]

```csharp
for (int index = 0; index < doc.Layers.Count; index++)
    if (!doc.Layers[index].IsDeleted) names.Add(doc.Layers[index].Name);
```
