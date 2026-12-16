# [TRZ2033]

A document receives an attribute or geometry edit when the object commits or its table receives the edited value for that object. User string setters and removers write through immediately. A value detached with `EnsurePrivateCopy` can be edited independently.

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
