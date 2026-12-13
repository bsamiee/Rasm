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

`default` of an unconstrained type parameter is `null` for references and a real value (`0`, `false`) for structs, so `==`, `Equals`, and `EqualityComparer<T>.Default` tests against it confuse a present zero with absence. Numeric constraints keep zero tests.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` reads the `default` of a type parameter as absence, return absence from the producer as `Option<A>` and match `None`
```
