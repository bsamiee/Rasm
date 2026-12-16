# [TRZ2309]

Grasshopper 2 refuses incompatible conversion signatures, unbound generic conversion methods, and conversions with `Merit.Zilch`. The diagnostic also reports a constant malformed composite format, a setting with a missing name or file or a type the reader cannot deserialize, registration arguments the host refuses, and assignment that overwrites the sandbox subscription list.

Settings register during construction. Assistant implementations can register directly through their interfaces. A custom format supplied at runtime remains valid when it conforms to the composite-format contract.

## [01]-[REPORTS]

```csharp
[Merit(Merit.Fair)]
public static int Counted(string text) => text.Length;
```

```csharp
ConversionRepository.CustomError(typeof(string), typeof(int), "Cannot convert {2}");
```

## [02]-[KEEPS]

```csharp
[Merit(Merit.Fair)]
public static void Counted(string text, out int count) => count = text.Length;
```

```csharp
ConversionRepository.CustomError(typeof(string), typeof(int), "Cannot convert {0} to {1}");
```
