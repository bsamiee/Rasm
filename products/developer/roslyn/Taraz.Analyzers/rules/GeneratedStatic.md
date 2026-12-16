# [TRZS1000]

Suppresses `CA1000` on generated static members and validation error factories.

A handwritten static method on a generic Thinktecture type still receives `CA1000` unless it implements the validation error factory contract.

## [01]-[SUPPRESSES]

```csharp
public sealed class Rejection<T> : IValidationError<Rejection<T>> {
    public static Rejection<T> Create(string message) => new();
}
```

## [02]-[KEEPS]

```csharp
public sealed class Rejection<T> : IValidationError<Rejection<T>> {
    public static Rejection<T> Empty() => new();
}
```
