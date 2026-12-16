# [TRZ2049]

Component index read before an edit that renumbers components, read it again after.

## [01]-[REPORTS]

```csharp
internal static BrepFace Merged(Brep brep, double tolerance) {
    int face = brep.Faces[0].FaceIndex;
    _ = brep.MergeCoplanarFaces(tolerance);
    return brep.Faces[face];
}
```

## [02]-[KEEPS]

```csharp
internal static BrepFace Merged(Brep brep, double tolerance) {
    _ = brep.MergeCoplanarFaces(tolerance);
    int face = brep.Faces[0].FaceIndex;
    return brep.Faces[face];
}
```
