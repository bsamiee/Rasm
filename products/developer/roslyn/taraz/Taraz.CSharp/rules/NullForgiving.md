# [TRZ3105]

Null-forgiving operator on a nullable result, state the absence.

Output contracts can require a nonnullable value. Contract exemptions cover assignment right sides where a method supplies the required value.

## [01]-[REPORTS]

```csharp
private static string? Found() => null;

internal static string Read() => Found()!;
```

## [02]-[KEEPS]

```csharp
private string? _stored;

internal string Stored() => _stored!;
```
