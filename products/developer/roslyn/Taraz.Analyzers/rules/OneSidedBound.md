# [TRZ1107]

Validation bounds allow an infinite value.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `OneSidedBound`                  |
|  [02]   | Category | `Code.Thinktecture`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `OneSidedBoundAnalyzer`          |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

In the `ValidateFactoryArguments` partial hook, a lower bound alone admits positive infinity, and an upper bound alone admits negative infinity. A disjunction can admit infinity even when it mentions both bounds or includes a finiteness test. Each accepting path needs to reject both infinities.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` can pass `ValidateFactoryArguments` with an infinite value, require `{1}.IsFinite({0})` or bounds that reject both infinities
```
