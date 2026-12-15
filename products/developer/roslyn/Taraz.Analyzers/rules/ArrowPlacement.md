# [TRZ3050]

Expression body arrow on the wrong line, move it.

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
