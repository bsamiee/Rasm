# [TRZ2031]

Whole archive read for one part, call the static reader.

## [01]-[REPORTS]

```csharp
string notes = File3dm.Read(path).Notes.Notes;
```

## [02]-[KEEPS]

```csharp
using File3dm model = File3dm.Read(path);
(string notes, int objects) = (model.Notes.Notes, model.Objects.Count);
```
