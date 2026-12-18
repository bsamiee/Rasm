# [TRZ3124]

Degrees converted to radians by a written factor, call `DegreesToRadians`.

Conversions cover `Half` arithmetic with `Half.Pi` and a denominator of 180.

## [01]-[REPORTS]

```csharp
double turn = degrees * Math.PI / 180;
Half small = angle * Half.Pi / (Half)180;
```

## [02]-[KEEPS]

```csharp
double grade = degrees * Math.PI / 200;
```
