# [TRZ3056]

`Dispose(bool)` that releases a managed member for a finalizer, so test the parameter first.

Finalizers call `Dispose(false)` on their own thread and in no order, so a member with a finalizer can already be finished. Releases are followed through `Dispose`, `DisposeAsync`, and `Close`, options and collections, and helpers in the same project.

Members without a finalizer, members derived from `CriticalFinalizerObject` (`SafeHandle`), and members typed as an interface are kept.

## [01]-[REPORTS]

```csharp
internal sealed class HostView : NSView {
    private NSTimer? _timer;

    protected override void Dispose(bool disposing) {
        _timer?.Dispose();
        base.Dispose(disposing);
    }
}
```

## [02]-[KEEPS]

```csharp
protected override void Dispose(bool disposing) {
    if (disposing) _timer?.Dispose();
    base.Dispose(disposing);
}
```
