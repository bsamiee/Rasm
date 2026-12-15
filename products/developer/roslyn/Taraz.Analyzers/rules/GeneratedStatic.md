# [TRZS1000]

Suppresses `CA1000` on static members of generic Thinktecture types and validation error factories.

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
