# [TRZ3141]

Event assigned a handler, which removes every other subscriber.

Constructors, assignments of null or an empty handler, and members that read the event are left alone.

## [01]-[REPORTS]

```csharp
internal sealed class Session {
    internal event EventHandler? Closed;

    internal void Watch() => Closed = Logged;

    private void Logged(object? sender, EventArgs e) { }
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Session {
    internal event EventHandler? Closed;

    internal void Watch() => Closed += Logged;

    internal void Reset() => Closed = null;

    private void Logged(object? sender, EventArgs e) { }
}
```
