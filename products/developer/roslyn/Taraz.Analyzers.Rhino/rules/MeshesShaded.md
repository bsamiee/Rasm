# [TRZ2041]

Batch repeated draws of the same mesh with the same material. `DrawMeshesShaded` can reorder different meshes by vertex attributes. Draw them individually when their order matters.

## [01]-[REPORTS]

```csharp
foreach (Mesh part in Enumerable.Repeat(mesh, 3)) pipeline.DrawMeshShaded(part, material);
```

## [02]-[KEEPS]

```csharp
pipeline.DrawMeshesShaded(Enumerable.Repeat(mesh, 3), material);
foreach (Mesh part in meshes) pipeline.DrawMeshShaded(part, material);
```
