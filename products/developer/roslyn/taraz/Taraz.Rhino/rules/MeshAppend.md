# [TRZ2030]

Pass a sequence of non-null meshes to `Mesh.Append(IEnumerable<Mesh>)`. The single-mesh overload skips null, and the batch overload throws if it encounters one. Filter the inputs before calling the batch overload.

## [01]-[REPORTS]

```csharp
joined.Append(new Mesh[] { first, null!, last });
```

## [02]-[KEEPS]

```csharp
joined.Append(parts.OfType<Mesh>());
```

```csharp
foreach (Mesh? part in parts) joined.Append(part);
```
