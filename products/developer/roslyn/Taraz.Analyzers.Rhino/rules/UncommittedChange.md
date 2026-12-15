# [TRZ2033]

Object attributes or geometry changed with no commit, call `CommitChanges`.

## [01]-[REPORTS]

```csharp
RhinoObject found = doc.Objects.FindId(id);
found.Attributes.LayerIndex = 2;
```

## [02]-[KEEPS]

```csharp
RhinoObject found = doc.Objects.FindId(id);
found.Attributes.LayerIndex = 2;
found.CommitChanges();
```
