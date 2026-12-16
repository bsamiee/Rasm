# [TRZ3125]

Radians converted to degrees by a written factor, call `RadiansToDegrees`.

The conversion also applies to `Half` arithmetic with a numerator of 180 and a denominator of `Half.Pi`.

## [01]-[REPORTS]

```csharp
double turn = radians * 180 / Math.PI;
Half small = angle * (Half)180 / Half.Pi;
```

## [02]-[KEEPS]

```csharp
double grade = radians * 200 / Math.PI;
```
