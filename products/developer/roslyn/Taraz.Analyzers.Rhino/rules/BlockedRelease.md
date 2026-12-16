# [TRZ2043]

A release running on the UI thread can deadlock by waiting for work it just posted to that thread. Calling `ConfigureAwait(false)` changes where a continuation runs. It cannot make queued UI work complete during a synchronous wait.

A finalizer that invokes the UI thread synchronously can stall other finalizers. This also applies when the UI thread is itself waiting for finalization.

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

An already completed task or a bounded wait does not establish an indefinite wait. A release callback supplied to `use`, `Finally` or a configured release member has the same lifetime concern as a disposal method.
