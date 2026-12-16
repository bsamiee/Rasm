# [TRZ3101]

Type name stored as text, store the type.

A type name can pass through several methods before it reaches a stored member. The analysis follows each parameter through those calls and stops when a path repeats.

## [01]-[REPORTS]

```csharp
internal sealed record Label(string Text);

internal static Label Named(Type type) => new(type.Name);
```

## [02]-[KEEPS]

```csharp
internal static Exception Refused(Type type) => new InvalidOperationException(type.Name);
```
