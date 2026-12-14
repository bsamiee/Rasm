# [TRZ3035]

Read a gradient coefficient with HyperJet's `G(i)` or a Hessian coefficient with `H(i, j)`. Extracting a complete derivative allocates and copies every coefficient. The direct member reads the same value when the indices fit the dual number's fixed size.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `DerivativeElement`              |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `DerivativeElementRule`          |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[EXTRACTION]

```csharp
double first = jet.GetGradient()[0];
double mixed = jet.GetHessian()[1, 0];
```

## [03]-[DIRECT_READ]

```csharp
double first = jet.G(0);
double mixed = jet.H(1, 0);
```

Keep the array for a full derivative or an independent buffer. The rule preserves expression trees and argument text captured by `CallerArgumentExpression`. It requires constant, in-range indices because array indexing and direct reads throw different exceptions outside that range.

## [04]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Read the coefficient with HyperJet's `{0}` member
```
