# [TRZ2043]

Releases running on the UI thread can deadlock by waiting for work they posted there. `AnimationServer.Run` and `PackageRestore.Restore` in Grasshopper 2 also finish on the UI thread. `Dispose(bool)` is a release. `ConfigureAwait(false)` changes where a continuation runs, and cannot complete queued UI work during a synchronous wait.

Finalizers invoking the UI thread synchronously can stall other finalizers, including while UI thread waits for finalization. `Dispose(bool)` runs inside a finalizer wherever `disposing` is false.

## [01]-[REPORTS]

```csharp
public void Dispose() => Application.Instance.InvokeAsync(static () => { }).Wait();

~Held() => Application.Instance.Invoke(static () => { });
```

## [02]-[KEEPS]

```csharp
public async ValueTask DisposeAsync()
    => await Application.Instance.InvokeAsync(static () => { });

protected override void Dispose(bool disposing) {
    if (disposing) Application.Instance.Invoke(static () => { });
    base.Dispose(disposing);
}
```

Completed tasks and bounded waits establish no indefinite wait. Release callbacks supplied to `use`, `Finally`, or a method with a `Cleanup` row in `MemberRoles.txt` or `MemberRoles.<name>.txt` share a disposal method's lifetime concern.
