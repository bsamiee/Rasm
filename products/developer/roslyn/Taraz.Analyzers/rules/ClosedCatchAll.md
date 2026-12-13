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

Use generated `Switch` when a switch names a smart enum or union case and includes a catch-all arm. Use it for `is` or `as` chains that select different cases of the same value. Patterns still work for a single predicate or projection.

Taraz recognizes renamed ad hoc union members and generic cases. Repeated reads of a generated member count as one value only when they refer to the same receiver.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
{0} over `{1}` hides unhandled cases, call generated `{2}`
```
