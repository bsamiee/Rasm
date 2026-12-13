# [TRZ3026]

Pass `computeVectors: false` to Math.NET's `Svd` when every read uses the singular values, rank, condition number, or spectral norm. Math.NET can skip singular-vector updates, while `Solve`, `U`, and `VT` still require vectors.

## [01]-[FACTORING]

```csharp
Svd<double> spectrum = matrix.Svd();
(int, double) measures = (spectrum.Rank, spectrum.ConditionNumber);
```

## [02]-[SPECTRUM]

```csharp
Svd<double> spectrum = matrix.Svd(computeVectors: false);
(int, double) measures = (spectrum.Rank, spectrum.ConditionNumber);
```
