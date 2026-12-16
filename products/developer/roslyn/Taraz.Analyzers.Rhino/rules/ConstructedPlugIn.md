# [TRZ2047]

The Rhino plug-in manager owns plug-in construction. Retrieve the loaded instance through `PlugIn.Find`. Direct construction, construction through a type parameter, and `Activator.CreateInstance` all enter the same host-owned constructor.

## [01]-[REPORTS]

```csharp
internal static PlugIn Made() => new Shell();

internal static T Activated<T>() where T : PlugIn, new() => Activator.CreateInstance<T>();
```

## [02]-[KEEPS]

```csharp
internal static PlugIn? Found(Guid id) => PlugIn.Find(id);
```
