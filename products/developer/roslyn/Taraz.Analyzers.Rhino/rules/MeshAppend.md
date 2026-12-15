# [TRZ2030]

`Append` called per mesh, append the sequence.

## [01]-[REPORTS]

```csharp
foreach (Mesh part in parts) joined.Append(part);
```

## [02]-[KEEPS]

```csharp
foreach (Mesh part in parts) {
    part.Transform(placement);
    joined.Append(part);
}
```
