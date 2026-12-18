# [TRZ3043]

Release that creates the value it releases, so test whether it was created first.

Getters that assign their field through `??=`, a null test, or `LazyInitializer.EnsureInitialized` create it on first read. Each release must establish that the field holds a value.

## [01]-[REPORTS]

```csharp
public void Dispose() => _session.Value.Dispose();

private Session Current {
    get {
        if (_current is null) _current = new Session();
        return _current;
    }
}

public void Dispose() => Current.Dispose();
```

## [02]-[KEEPS]

```csharp
public void Dispose() {
    if (_session.IsValueCreated) _session.Value.Dispose();
}

public void Dispose() => _current?.Dispose();
```
