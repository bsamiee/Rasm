# [TRZ1104]

Throwing factory on caller data, return `Fin` through `Validate`.

The rule recognizes runtime throw helpers, nonreturning methods and parsing contracts. A logging method on an exception type can return normally.

## [01]-[REPORTS]

```csharp
[ValueObject<string>]
internal sealed partial class Code {
    static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref string value) =>
        value = value.Length > 0 ? value : throw new ArgumentException("blank code");
}

internal static class Codes {
    internal static Code Read(string text) => Code.Create(text);
}
```

## [02]-[KEEPS]

```csharp
[ValueObject<string>]
internal sealed partial class Code {
    internal static readonly Code Default = Create("main");

    static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref string value) =>
        validationError = value.Length > 0 ? null : new ValidationError("blank code");
}

internal static class Codes {
    internal static ValidationError? Read(string text, out Code? code) => Code.Validate(text, null, out code);
}
```
