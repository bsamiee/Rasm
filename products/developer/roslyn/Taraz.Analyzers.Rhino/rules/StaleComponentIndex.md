# [TRZ2049]

Topology edits can invalidate Brep component indices. Removing an entry from `NamedViewTable` can shift later positions. Resolve the index after editing its collection. A saved index can still describe the earlier position in a log or record.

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
