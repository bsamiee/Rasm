# [TRZ1024]

`Try.lift` over a release run on the spot drops the release failure, so acquire through `use` and release at the owning `Bracket`.

## [01]-[REPORTS]

```csharp
internal static Fin<Unit> Released(IDisposable resource) => Try.lift(resource.Dispose).Run();
```

## [02]-[KEEPS]

```csharp
internal static Fin<Unit> Deleted(string path) => Try.lift(() => File.Delete(path)).Run();
```
