# [TRZ3026]

Singular vectors computed for a read of singular values alone, pass `computeVectors: false`.

A `nameof` use of the decomposition does not consume its vectors. The rule follows overrides of the spectrum properties and still requires an actual spectrum read.

## [01]-[REPORTS]

```csharp
Svd<double> spectrum = matrix.Svd(computeVectors: true);
(int, double) measures = (spectrum.Rank, spectrum.ConditionNumber);
```

## [02]-[KEEPS]

```csharp
Svd<double> decomposition = matrix.Svd();
Matrix<double> solved = decomposition.Solve(rhs);
```
