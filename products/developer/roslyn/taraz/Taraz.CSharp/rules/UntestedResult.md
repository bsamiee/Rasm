# [TRZ3052]

Failure result used with no test. Index searches return a negative index when nothing matches, and `CultureInfo.LCID` returns 4096 for a culture without an assigned identifier. SkiaSharp factories return null with no nullable annotation. AppKit and Metal bindings declare some results as never null where the native member returns `nil`.

Reports cover a member access, subscript, loop, conversion or argument that refuses the failure value, unless every path to it excludes that value. A condition that searches the same text for the same value counts as a test. Annotated nullable results belong to the compiler when nullable warnings are enabled.

## [01]-[REPORTS]

```csharp
static string Before(string text) => text.Substring(0, text.IndexOf(':'));

static SKCanvas Canvas(SKImageInfo info) => SKSurface.Create(info).Canvas;
```

## [02]-[KEEPS]

```csharp
static string Before(string text) => text.IndexOf(':') is >= 0 and var at ? text.Substring(0, at) : text;

static string Prefix(string text) => text.Contains(':') ? text.Substring(0, text.IndexOf(':')) : text;
```
