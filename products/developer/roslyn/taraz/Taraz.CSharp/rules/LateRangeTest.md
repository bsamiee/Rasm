# [TRZ3134]

Integer conversion throws before the range test that follows it, test the source value first.

Reports need a test of both bounds on the converted value and a source that reaches a parameter. Conversions inside a `try` with a `catch` are left alone.

## [01]-[REPORTS]

```csharp
internal static int? Column(double offset, int columns) {
    int column = checked((int)Math.Floor(offset));
    return column >= 0 && column < columns ? column : null;
}
```

## [02]-[KEEPS]

```csharp
internal static int? Column(double offset, int columns)
    => Math.Floor(offset) is var column && column >= 0d && column < columns ? checked((int)column) : null;
```
