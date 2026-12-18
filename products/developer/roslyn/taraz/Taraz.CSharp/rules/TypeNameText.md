# [TRZ3101]

Type name stored as text, store the type.

Type names can pass through methods before reaching a stored member, including methods returning an effect, option or sequence of it. Errors, exceptions and types a serializer writes keep names as text.

## [01]-[REPORTS]

```csharp
internal sealed record Label(string Text);

internal static Label Named(Type type) => new(type.Name);

internal static Task<Label> Saved(Type type) => Save(type.Name);

private static Task<Label> Save(string text) => Task.FromResult(new Label(text));
```

## [02]-[KEEPS]

```csharp
internal static Exception Refused(Type type) => new InvalidOperationException(type.Name);
```
