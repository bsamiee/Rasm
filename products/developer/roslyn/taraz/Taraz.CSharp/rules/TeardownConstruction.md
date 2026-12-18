# [TRZ3043]

Release that creates the value it releases, so test whether it was created first.

Reads of the same getter share its backing field analysis. Each release must still establish that the field holds a value.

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
