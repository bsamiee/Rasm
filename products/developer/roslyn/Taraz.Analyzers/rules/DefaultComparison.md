# [TRZ3016]

Type parameter `default` read as absence, return `Option`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `DefaultComparison`              |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `DefaultComparisonRule`          |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Comparisons against a proven `default` can treat a valid struct value as absent. Numeric and reference constraints keep their existing comparisons.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` reads the `default` of a type parameter as absence, return absence from the producer as `Option<A>` and match `None`
```
