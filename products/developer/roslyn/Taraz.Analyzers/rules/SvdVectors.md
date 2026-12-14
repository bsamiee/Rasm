# [TRZ3026]

Pass `computeVectors: false` to Math.NET's `Svd` when every read uses the singular values, rank, condition number, or spectral norm. Math.NET can skip singular-vector updates, while `Solve`, `U`, and `VT` still require vectors.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `SvdVectors`                     |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `SvdVectorsRule`                 |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[FACTORING]

```csharp
Svd<double> spectrum = matrix.Svd();
(int, double) measures = (spectrum.Rank, spectrum.ConditionNumber);
```

## [03]-[SPECTRUM]

```csharp
Svd<double> spectrum = matrix.Svd(computeVectors: false);
(int, double) measures = (spectrum.Rank, spectrum.ConditionNumber);
```

## [04]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Pass `computeVectors: false` to `Svd` when only singular values are used
```
