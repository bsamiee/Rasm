# [TRZ3038]

Derived record member stored at construction, compute it from the members.

## [01]-[REPORTS]

```csharp
internal sealed record Job(string Folder, string Stem) {
    internal string Path { get; } = Folder + "/" + Stem;

    internal Job Renamed(string stem) => this with { Stem = stem };
}
```

## [02]-[KEEPS]

```csharp
internal sealed record Job(string Folder, string Stem) {
    internal string Path => Folder + "/" + Stem;

    internal Guid Id { get; } = Guid.NewGuid();
}
```
