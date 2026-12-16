# [TRZ3046]

Disposable created inside a lambda for one read, so hold it under `using` or `use`.

The rule follows both `IDisposable` and `IAsyncDisposable`. An explicit release consumes the resource, while reading a scalar leaves the caller responsible for disposal.

## [01]-[REPORTS]

```csharp
paths.Map(static path => new FileStream(path, FileMode.Open).Length);
```

## [02]-[KEEPS]

```csharp
paths.Map(static path => new MemoryStream(Encoding.UTF8.GetBytes(path)).Length);
```
