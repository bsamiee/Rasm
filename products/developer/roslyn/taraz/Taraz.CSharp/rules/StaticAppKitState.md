# [TRZ3128]

AppKit state built in a static initializer, build it on the main thread.

Static constructors count as static initializers. Constants, `nameof` operands, deferred delegate bodies and members marked `ThreadSafe` are left alone.

## [01]-[REPORTS]

```csharp
internal static class Palette {
    private static readonly NSColor s_accent = NSColor.Red;
}

internal static class Cursors {
    private static readonly NSCursor s_pointer;

    static Cursors() => s_pointer = NSCursor.PointingHandCursor;
}
```

## [02]-[KEEPS]

```csharp
internal static class Palette {
    private static readonly Lazy<NSColor> s_accent = new(() => NSColor.Red);
}
```
