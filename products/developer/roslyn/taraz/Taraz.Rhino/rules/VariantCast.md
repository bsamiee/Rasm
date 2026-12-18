# [TRZ2046]

Rhino's built-in render parameter readers return an internal variant as `object` or `IConvertible`. A cast to a number or string throws. An `as` conversion returns null, and a type or constant pattern never matches. The variant implements `IConvertible` for supported conversions.

TRZ2046 follows a local through branches and reports when every reaching value comes from a matching render parameter reader. A test stays unreported when the same value also reaches a conversion.

## [01]-[REPORTS]

```csharp
static double Strength(RenderContent content) {
    object value = content.GetParameter("strength");
    return (double)value;
}

static double Amount(RenderContent content) => content.GetParameter("amount") is double amount ? amount : 0.0;
```

## [02]-[KEEPS]

```csharp
static double? Strength(RenderContent content)
    => content.GetParameter("strength") is IConvertible value
        ? value.ToDouble(CultureInfo.InvariantCulture)
        : null;

static double Amount(RenderContent content) {
    object value = content.GetParameter("amount");
    return value is double amount ? amount : Convert.ToDouble(value, CultureInfo.InvariantCulture);
}
```
