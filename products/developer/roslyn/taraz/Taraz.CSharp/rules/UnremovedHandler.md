# [TRZ3053]

Handler left on a static event by an instance that ends, so unsubscribe the delegate that was registered.

Instances that end are disposables and types with a `ScopedLifetime` row in an additional file named `MemberRoles.txt` or `MemberRoles.<name>.txt`. Types with a `ProcessLifetime` row stay silent. Removing another method, a separately written lambda, or a handler the same body subscribes again leaves the instance alive.

## [01]-[REPORTS]

```csharp
internal sealed class Watcher : IDisposable {
    internal Watcher() => SystemEvents.DisplaySettingsChanged += Changed;

    public void Dispose() => SystemEvents.DisplaySettingsChanged -= Ignored;

    private void Changed(object? sender, EventArgs e) { }

    private void Ignored(object? sender, EventArgs e) { }
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Watcher : IDisposable {
    internal Watcher() => SystemEvents.DisplaySettingsChanged += Changed;

    public void Dispose() => SystemEvents.DisplaySettingsChanged -= Changed;

    private void Changed(object? sender, EventArgs e) { }
}
```
