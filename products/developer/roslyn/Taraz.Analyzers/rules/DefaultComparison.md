# [TRZ3016]

Type parameter `default` read as absence, return `Option`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `DefaultComparison`              |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `DefaultComparisonAnalyzer`      |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

A comparison against a proven `default` value can confuse a valid struct value with absence. Numeric and reference-constrained comparisons retain their contracts.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` reads the `default` of a type parameter as absence, return absence from the producer as `Option<A>` and match `None`
```
