# [TRZ3046]

New disposable that code reads and drops, so hold it under `using` or `use`.

Constructors and `File` openers count inside a lambda, as CA2000 reads no lambda body. SDK members that return a new native copy on each call count everywhere, and setting such a property copies the value. Outputs an SDK member fills on failure need a release on every path. `EnableCustomGrips` owns its argument only when it returns true, so a refused one stays with its caller.

Uses are followed through locals, patterns, conditional access, LanguageExt results, and helpers in the same project. Values returned, stored, or passed to other code are kept.

## [01]-[REPORTS]

```csharp
paths.Map(static path => new FileStream(path, FileMode.Open).Length);

Guid shown = viewport.DisplayMode.Id;

if (!brep.TryGetExtrusion(out Extrusion extrusion)) return null;
return extrusion;

objects.ForEach(static held => held.EnableCustomGrips(new BoxGrips()));
```

## [02]-[KEEPS]

```csharp
paths.Map(static path => new MemoryStream(Encoding.UTF8.GetBytes(path)).Length);

using DisplayModeDescription mode = viewport.DisplayMode;
Guid shown = mode.Id;

if (brep.TryGetExtrusion(out Extrusion extrusion)) return extrusion;
extrusion.Dispose();
return null;

objects.ForEach(static held => {
    BoxGrips grips = new();
    if (!held.EnableCustomGrips(grips)) grips.Dispose();
});
```
