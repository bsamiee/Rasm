# [TRZ2046]

Rhino's built-in render parameter readers return an internal variant as `object`. A numeric cast unboxes the object and can throw. An `as` conversion to a nullable number can return null. The variant implements `IConvertible` for supported conversions.

TRZ2046 follows a local through branches and reports when every reaching value comes from a matching render parameter reader.

## [01]-[REPORTS]

```csharp
static double Strength(RenderContent content) {
    object value = content.GetParameter("strength");
    return (double)value;
}
```

## [02]-[KEEPS]

```csharp
static double? Strength(RenderContent content)
    => content.GetParameter("strength") is IConvertible value
        ? value.ToDouble(CultureInfo.InvariantCulture)
        : null;
```
