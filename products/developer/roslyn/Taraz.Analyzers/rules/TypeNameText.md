# [TRZ3101]

Type name stored as text, store the type.

Type names can pass through methods before reaching a stored member. Analysis follows each parameter across calls and stops when a path repeats.

## [01]-[REPORTS]

```csharp
internal sealed record Label(string Text);

internal static Label Named(Type type) => new(type.Name);
```

## [02]-[KEEPS]

```csharp
internal static Exception Refused(Type type) => new InvalidOperationException(type.Name);
```
