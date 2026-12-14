# [TRZ3002]

Catch-all arm over covered enum, delete the arm.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `CoveredCatchAll`                |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `CatchAllArmRule`                |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Switch expressions over non-`[Flags]` enums with arms naming every member hold no catch-all arm.

Arms that throw over a value cast from a number stay silent, as the number can match no member.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Catch-all arm over `{0}` matches no declared member, delete the arm
```
