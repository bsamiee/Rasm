# [TRZ3111]

Throwing wrapper declared in another file with a `Try` sibling, call the `Try` form.

## [01]-[REPORTS]

```csharp
// Parsing.cs
internal static int Count(string text) => int.TryParse(text, out int parsed) ? parsed : throw new FormatException(text);

// Reader.cs
internal static int Read(string text) => Parsing.Count(text);
```

## [02]-[KEEPS]

```csharp
// Reader.cs
internal static int Read(string text) => int.TryParse(text, out int parsed) ? parsed : 0;
```
