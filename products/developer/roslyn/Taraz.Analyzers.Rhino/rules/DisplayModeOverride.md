# [TRZ2007]

Both `SetDisplayModeOverride` overloads read the supplied mode's ID. A null mode fails before Rhino receives the request. Use `RemoveDisplayModeOverride` to clear an override. Reading the native setter's Boolean result is valid.

## [01]-[REPORTS]

```csharp
static void Clear(ObjectAttributes attributes, Guid viewport)
    => attributes.SetDisplayModeOverride(null, viewport);
```

## [02]-[KEEPS]

```csharp
static void Clear(ObjectAttributes attributes, Guid viewport)
    => attributes.RemoveDisplayModeOverride(viewport);

static bool Apply(ObjectAttributes attributes, DisplayModeDescription mode)
    => attributes.SetDisplayModeOverride(mode);
```
