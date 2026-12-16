# [TRZ1024]

`Try.lift` over a release run on the spot drops the release failure, so acquire through `use` and release where its scope ends.

The delegate must name the release method or perform the release as its only operation. A nested or conditional release does not describe the whole action.

## [01]-[REPORTS]

```csharp
internal static Fin<Unit> Released(IDisposable resource) => Try.lift(resource.Dispose).Run();
```

## [02]-[KEEPS]

```csharp
internal static Fin<Unit> Deleted(string path) => Try.lift(() => File.Delete(path)).Run();
```
