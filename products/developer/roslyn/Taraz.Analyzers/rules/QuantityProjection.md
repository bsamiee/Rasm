# [QUANTITY_PROJECTION]

`TRZ3033` reports a typed UnitsNet conversion whose result is read immediately as a scalar.

## [01]-[REPORTED]

```csharp
QuantityValue value = temperature.ToUnit(unit, converter).Value;
```

## [02]-[REBUILT]

```csharp
QuantityValue value = temperature.As(unit, converter);
```

Both calls use that converter's typed conversion. The scalar overload also preserves affine conversions such as Celsius to Fahrenheit. Read another quantity when its unit remains part of the result. Custom quantity implementations can apply their own construction policy and keep their conversion path.
