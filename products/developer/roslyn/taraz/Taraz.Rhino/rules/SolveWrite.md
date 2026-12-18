# [TRZ2310]

Solves can rerun after every upstream change. Object edits, document table edits, and scripts a solve reaches can run repeatedly, even when the solver dispatches them to the UI thread. Publish geometry on component outputs and write it during an explicit bake. Documents the code opens headlessly can be edited.

## [01]-[REPORTS]

```csharp
protected override void Process(IDataAccess access) => _ = _document.Objects.AddPoint(Point3d.Origin);
```

## [02]-[KEEPS]

```csharp
protected override void Process(IDataAccess access) => access.SetItem(0, Point3d.Origin);
```

```csharp
protected override void Process(IDataAccess access) {
    using RhinoDoc file = RhinoDoc.CreateHeadless(null);
    _ = file.Objects.AddPoint(Point3d.Origin);
    access.SetItem(0, file.Objects.Count);
}
```
