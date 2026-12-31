# [TNETS0007]

Suppresses `CA1508` on a null test of a result whose member returns null for input it rejects.

`CA1508` assumes the result of a static `Create` method is never null. Members that answer null come from `NullResults.txt` or `NullResults.<name>.txt` additional files, one documentation ID per line. Second tests of a previously tested value stay reported.

## [01]-[SUPPRESSES]

```csharp
internal static SKSurface Open(SKImageInfo info) => SKSurface.Create(info) ?? throw new InvalidOperationException($"{info.Width} by {info.Height} is too large");
```

## [02]-[KEEPS]

```csharp
internal static class Palettes {
    internal static Palette Create() => new();

    internal static Palette Default() => Create() ?? new();
}
```
