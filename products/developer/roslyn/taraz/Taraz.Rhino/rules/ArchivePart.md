# [TRZ2031]

Dispose the `File3dm` that `Read` or `ReadSettings` opens. When you need only one part, use its dedicated reader if its return value and failure behavior suit the caller.

## [01]-[REPORTS]

```csharp
string notes = File3dm.Read(path).Notes.Notes;
string author = File3dm.ReadSettings(path).CreatedBy;
```

## [02]-[KEEPS]

```csharp
string notes = File3dm.ReadNotes(path);
using File3dm model = File3dm.Read(path);
(string fullNotes, int objects) = (model.Notes.Notes, model.Objects.Count);
```
