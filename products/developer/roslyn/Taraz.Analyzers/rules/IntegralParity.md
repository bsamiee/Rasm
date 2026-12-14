# [TRZ3027]

Parity test false for negative odd numbers, use the numeric predicate.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `IntegralParity`                 |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `IntegralParityRule`             |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

The remainder of a negative odd number is -1, so `row % 2 == 1` answers false for -3 and `row % 2 != 1` answers true. `int.IsOddInteger(row)` and `int.IsEvenInteger(row)` read the low bit.

Comparisons with 0 are right for every sign and stay silent, as do unsigned operands, `Length` and `Count`, divisors other than a literal `2`, lifted arithmetic, and expression trees.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` is wrong for a negative odd `{3}`, whose remainder is -1, write `{1}.{2}({3})`
```
