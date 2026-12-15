# [TRZ2026]

Successful plug-in load can return an empty ID.

## [01]-[REPORTS]

```csharp
internal static Guid Loaded(string path)
    => PlugIn.LoadPlugIn(path, out Guid id) is LoadPlugInResult.Success ? id : throw new InvalidOperationException(path);
```

## [02]-[KEEPS]

```csharp
internal static Guid Loaded(string path)
    => PlugIn.LoadPlugIn(path, out Guid id) is LoadPlugInResult.Success && id != Guid.Empty ? id : throw new InvalidOperationException(path);
```
