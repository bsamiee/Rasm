# [TRZ1101]

Catch-all arm or conditional dispatch over a smart enum or union, call generated `Switch`.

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

A switch that names a case of a Thinktecture smart enum or union uses its generated `Switch` in place of a catch-all arm. A chain of `is` or `as` tests dispatching different cases of the same bound value also uses `Switch`. A single case predicate or payload projection can use a pattern directly.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
{0} over `{1}` hides unhandled cases, call generated `{2}`
```
