# [TRZ2046]

`Variant` parameter cast to a value type, convert the `Variant`.

## [01]-[REPORTS]

```csharp
internal static double Strength(RenderContent content) => (double)content.GetParameter("strength");
```

## [02]-[KEEPS]

```csharp
internal static double Strength(RenderContent content)
    => content.GetParameter("strength") is IConvertible held ? held.ToDouble(CultureInfo.InvariantCulture) : 0d;
```
