# [TRZ3035]

Derivative array copied for one coefficient, read it with `G` or `H`.

Array rank and supplied index count must match the direct reader. Fixes keep each index in source order.

## [01]-[REPORTS]

```csharp
double first = jet.GetGradient()[0];
double mixed = jet.GetHessian()[1, 0];
```

## [02]-[KEEPS]

```csharp
double[] gradient = jet.GetGradient();
double slope = gradient[0] + gradient[1];
```
