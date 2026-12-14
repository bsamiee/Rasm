# [TRZ3021]

Fixed-point state wraps itself each pass, join into a finite set.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `SelfNestingState`               |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `SelfNestingStateRule`           |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Loops testing their state for equality with the last pass never reach a fixed point when each pass constructs the next state around the previous one.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` wraps its previous value each pass and never equals it in the fixed-point test, join each pass into a value from a finite set (set union, bounded shape, operand roots)
```
