# [TRZ2053]

File options set on a local that no call receives. The diagnostic covers option types with a `ToDictionary` method, and any use of the local other than setting a member counts as passing it.

## [01]-[REPORTS]

```csharp
FileStpWriteOptions options = new();
options.SplitClosedSurfaces = true;
doc.Export(path);
```

## [02]-[KEEPS]

```csharp
FileStpWriteOptions options = new();
options.SplitClosedSurfaces = true;
doc.Export(path, options.ToDictionary());
```
