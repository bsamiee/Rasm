# [TRZ2041]

`DrawMeshShaded` per mesh with one material, call `DrawMeshesShaded`.

## [01]-[REPORTS]

```csharp
foreach (Mesh mesh in meshes) pipeline.DrawMeshShaded(mesh, material);
```

## [02]-[KEEPS]

```csharp
foreach (Mesh mesh in meshes) pipeline.DrawMeshShaded(mesh, materials[mesh]);
```
