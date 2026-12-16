# [TRZ2309]

Grasshopper 2 refuses incompatible conversion signatures, generic methods, and conversions with `Merit.Zilch`. A non-generic method on a generic type can register through a delegate bound to the constructed type. The input and output must still differ after binding. Plug-in discovery cannot construct an open conversion repository, and a method obtained from the open type definition still has unbound parameters.

The diagnostic also reports a constant malformed composite format, a setting with a missing name or file or a type the reader cannot deserialize, registration arguments the host refuses, and assignment that overwrites the sandbox subscription list.

Settings register during construction. Assistant implementations can register directly through their interfaces. A custom format supplied at runtime remains valid when it conforms to the composite-format contract.

Check conversion and assistant registration results because Grasshopper can refuse them. Use an `int`-backed enum with integer preset helpers.

Read hashes from a solution started in a validating mode. Disable plug-in resolution for file loads on a headless path. Read an `int` metadata entry before widening it to `BigInteger`. Find unbaked objects with `BakeDataState.None` in a separate search.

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
