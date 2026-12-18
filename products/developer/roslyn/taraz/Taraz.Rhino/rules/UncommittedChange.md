# [TRZ2033]

Documents receive attribute or geometry edits when the object commits or its table receives its edited value. User string setters and removers write through immediately. Values detached with `EnsurePrivateCopy` can be edited independently.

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

doc.Objects.FindId(id).Attributes.SetUserString("Label", label);
```
