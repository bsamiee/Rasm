# [TRZ1107]

Validation bounds a floating value from one side, add the other side or a finiteness test.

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

Relational tests on a floating value hold for the infinity past their open side, a validated value takes a bound on each side or a finiteness test.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` is bounded from one side alone in `ValidateFactoryArguments`, so an infinity passes, add `{1}.IsFinite({0})` or a bound on the other side
```
