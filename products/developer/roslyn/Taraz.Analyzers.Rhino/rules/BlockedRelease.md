# [TRZ2043]

Release waits on the main thread, post the work or close without it.

A release posting work with `Application.InvokeAsync` and waiting on it deadlocks when the main thread runs the release. A finalizer runs on the finalizer thread, where `RhinoApp.InvokeAndWait` and Eto `Application.Invoke` hold every finalizer behind the user interface. A `Dispose` calling `Application.Invoke` itself runs inline on the main thread and is left to review.

## [01]-[REPORTS]

```csharp
public void Dispose() => Application.Instance.InvokeAsync(static () => { }).Wait();

~Held() => RhinoApp.InvokeAndWait(static () => { });
```

## [02]-[KEEPS]

```csharp
public void Dispose() => _ = Application.Instance.InvokeAsync(static () => { });
```
