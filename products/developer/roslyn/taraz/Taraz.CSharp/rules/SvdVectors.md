# [TRZ3026]

Singular vectors computed for a read of singular values alone, pass `computeVectors: false`.

`nameof` uses of a decomposition consume no vectors. Analysis follows spectrum property overrides and requires a spectrum read.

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
