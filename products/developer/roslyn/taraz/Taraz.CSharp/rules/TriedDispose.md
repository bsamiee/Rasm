# [TRZ1024]

`Try.lift` over a release run on the spot drops the release failure, so acquire through `use` and close the scope with `Bracket()`.

Resources must be created in the same member, as a caller owns the release of one it passes in. Delegates must name the release method or perform release as their only operation.

## [01]-[REPORTS]

```csharp
static Fin<Unit> Closed() {
    MemoryStream stream = new();
    return Try.lift(stream.Dispose).Run();
}
```

## [02]-[KEEPS]

```csharp
static Fin<Unit> Released(IDisposable resource) => Try.lift(resource.Dispose).Run();
static Fin<Unit> Deleted(string path) => Try.lift(() => File.Delete(path)).Run();
```
