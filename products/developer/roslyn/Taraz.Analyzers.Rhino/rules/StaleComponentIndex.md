# [TRZ2049]

A topology edit can invalidate a previously read Brep component index. Find the component again before indexing the edited collection. A saved index can still describe the earlier topology in a log or record.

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
