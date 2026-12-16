# [TRZ1107]

Validation bounds allow an infinite value.

A false conjunct or a true alternative settles a branch even when another condition depends on caller data.

## [01]-[REPORTS]

```csharp
[ValueObject<double>]
internal sealed partial class Weight {
    static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double value) =>
        validationError = value < 0d ? new ValidationError("negative weight") : null;
}
```

## [02]-[KEEPS]

```csharp
[ValueObject<double>]
internal sealed partial class Weight {
    static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double value) =>
        validationError = value is >= 0d and <= 1_000d ? null : new ValidationError("weight outside 0 to 1000");
}
```
