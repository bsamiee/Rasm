# [TRZ1107]

Validation bounds allow an infinite value.

False conjuncts and true alternatives decide a branch even when another condition depends on caller data. A `switch` over a Boolean test takes the arm its result selects. An infinity that a conjunct forces onto another input follows that input through the rest of the conjunction, so a chain of comparisons ending at a finite bound keeps both ends closed.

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

[ValueObject<double>]
internal sealed partial class Span {
    static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double low, ref double high) =>
        validationError = double.IsFinite(low) && low <= high && high <= 1_000d ? null : new ValidationError("span outside its bounds");
}
```
