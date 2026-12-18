# [TRZ1104]

Throwing factory on runtime data, return `Fin` through `Validate`.

Arguments follow data flow from a parameter through locals, calls, and arithmetic. Constants and callbacks over constant sequences stay silent.

Inside `ValidateFactoryArguments`, analysis recognizes throw helpers, nonreturning methods, and parsing contracts. Logging methods on exception types can return normally.

Full assemblies keep their validation body, and a type without one stays silent. Reference assemblies omit it, so every generated factory and key conversion they declare counts as validating.

## [01]-[REPORTS]

```csharp
[ValueObject<string>]
internal sealed partial class Code {
    static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref string value) =>
        value = value.Length > 0 ? value : throw new ArgumentException("blank code");
}

internal static class Codes {
    internal static Code Read(string text) => Code.Create(text);

    internal static Code Joined(string area, int number) => Code.Create($"{area}-{number}");

    internal static Code Converted(string text) => (Code)text;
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

    internal static Code Chosen(bool draft) => Code.Create(draft ? "draft" : "final");
}
```
