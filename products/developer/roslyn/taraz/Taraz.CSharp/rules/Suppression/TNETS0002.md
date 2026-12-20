# [TNETS0002]

Suppresses `CA1000` on generated static members and validation error factories.

Handwritten static methods on generic Thinktecture types receive `CA1000` unless they implement the validation error factory contract.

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
