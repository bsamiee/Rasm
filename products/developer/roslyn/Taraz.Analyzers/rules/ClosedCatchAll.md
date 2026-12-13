# [TRZ1101]

Catch-all arm or type test over smart enum or union, call generated `Switch`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `ClosedCatchAll`                 |
|  [02]   | Category | `Code.Thinktecture`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `ClosedCatchAllAnalyzer`         |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Switches over Thinktecture unions or smart enums with an arm naming a case hold no catch-all arm, and `is` or `as` tests choosing a value over union cases call generated `Switch`, or `SwitchPartially` where they test one case of a type generating partial overloads.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
{0} over `{1}` hides unhandled cases, call generated `{2}`
```
