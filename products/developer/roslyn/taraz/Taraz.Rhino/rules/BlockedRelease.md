# [TRZ2043]

Releases running on the UI thread can deadlock by waiting for work they posted there. `ConfigureAwait(false)` changes where a continuation runs, and cannot complete queued UI work during a synchronous wait.

Finalizers invoking the UI thread synchronously can stall other finalizers, including while UI thread waits for finalization.

## [01]-[REPORTS]

```csharp
public void Dispose() => Application.Instance.InvokeAsync(static () => { }).Wait();

~Held() => RhinoApp.InvokeAndWait(static () => { });
```

## [02]-[KEEPS]

```csharp
public async ValueTask DisposeAsync()
    => await Application.Instance.InvokeAsync(static () => { });
```

Completed tasks and bounded waits establish no indefinite wait. Release callbacks supplied to `use`, `Finally`, or a configured release member share a disposal method's lifetime concern.
