# [TRZ2026]

The path overload of `PlugIn.LoadPlugIn` initializes its output to `Guid.Empty`. A successful load status alone does not establish a populated ID. Validate the returned ID or recover it through `PlugIn.IdFromPath`.

## [01]-[REPORTS]

```csharp
static Guid Load(string path)
    => PlugIn.LoadPlugIn(path, out Guid id) is LoadPlugInResult.Success
        ? id
        : throw new InvalidOperationException(path);
```

## [02]-[KEEPS]

```csharp
static Guid Load(string path)
    => PlugIn.LoadPlugIn(path, out Guid id) is LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded
        && !id.Equals(Guid.Empty)
        ? id
        : throw new InvalidOperationException(path);
```
