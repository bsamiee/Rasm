# [TRZ3043]

Release that creates the value it releases, so test whether it was created first.

## [01]-[REPORTS]

```csharp
public void Dispose() => _session.Value.Dispose();
```

## [02]-[KEEPS]

```csharp
public void Dispose() {
    if (_session.IsValueCreated) _session.Value.Dispose();
}
```
