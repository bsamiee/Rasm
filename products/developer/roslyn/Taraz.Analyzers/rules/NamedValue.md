# [TRZ3045]

Switch whose only arm always matches, inline or declare the value.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `NamedValue`                     |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `NamedValueRule`                 |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Switch expressions whose single arm matches every value: `x switch { var y => ... }`, `{ var (a, b) => ... }`, and `{ _ => ... }`. The fix writes the value in place when one read takes it and reading it earlier or later makes no difference.

Arms with a `when`, a property test, or a type test decide something and stay silent.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0} switch` has one arm and it always matches, so it decides nothing, {1}
```
