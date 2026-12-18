# [TRZ3128]

AppKit state built in a static initializer, build it on the main thread.

Constants, `nameof` operands, and deferred delegate bodies do not initialize AppKit. Runtime members must come from the assembly defining `NSApplication`.

## [01]-[REPORTS]

```csharp
internal static class Palette {
    private static readonly NSColor s_accent = NSColor.Red;
}
```

## [02]-[KEEPS]

```csharp
internal static class Palette {
    private static readonly Lazy<NSColor> s_accent = new(() => NSColor.Red);
}
```
