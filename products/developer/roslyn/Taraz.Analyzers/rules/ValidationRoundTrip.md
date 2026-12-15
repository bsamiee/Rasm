# [TRZ1004]

`Fin` round trip through `Validation`, delete both conversions.

## [01]-[REPORTS]

```csharp
internal static Fin<int> Checked(int value) => Positive(value).ToValidation().ToFin();
```

## [02]-[KEEPS]

```csharp
internal static Validation<Error, int> Sum(int left, int right) =>
    (Positive(left).ToValidation(), Positive(right).ToValidation()).Apply(static (first, second) => first + second).As();
```
