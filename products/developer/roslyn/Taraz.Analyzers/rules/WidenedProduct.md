# [TRZ3039]

Integer result widened after it overflowed, widen an operand.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `WidenedProduct`                 |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `WidenedProductRule`             |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Products of two variables and shifts by a variable whose result a conversion widens, explicit or implicit, and shifts of a narrower operand past the width of `int` (`bytes[0] << 24`). Cast one operand, and the operation runs at the wider type.

Products with a constant or `sizeof` operand stay silent, as do products of operands too narrow to overflow, and conversions to `double` or `decimal`, which round in place of cutting.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` is computed in `{1}` and widened to `{2}` afterwards, so it overflows or wraps first, widen an operand
```
