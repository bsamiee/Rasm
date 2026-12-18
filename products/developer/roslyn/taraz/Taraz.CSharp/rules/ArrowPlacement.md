# [TRZ3050]

Expression body arrow on the wrong line, move it.

When `indent_size` is tab and the file uses spaces, `tab_width` supplies the width. A clause on the final line can reuse the preceding line break.

Turn off `IDE0055` beside `TRZ3050`, as it formats line breaks and indentation around the arrow.

## [01]-[REPORTS]

```csharp
internal static class Shapes {
    internal static int Area(int width, int height) => width
        * height;

    internal static int Twice(int value)
        => value * 2;
}
```

## [02]-[KEEPS]

```csharp
internal static class Shapes {
    internal static int Area(int width, int height)
        => width
        * height;

    internal static int Twice(int value) => value * 2;
}
```
