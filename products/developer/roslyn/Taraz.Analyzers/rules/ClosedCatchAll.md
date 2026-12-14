# [TRZ1101]

Catch-all arm or conditional dispatch over a closed type, union, or smart enum, name every case.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `ClosedCatchAll`                 |
|  [02]   | Category | `Code.Thinktecture`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `ClosedCatchAllRule`             |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Use generated `Switch` when a switch names a smart enum or generated union case and includes a catch-all arm. Use it for `is` or `as` chains that select different cases of the same value. Patterns still work for a single predicate or projection.

C# `closed` types and `union` declarations have no generated `Switch`, and the compiler accepts a `_` or `var` arm after every case without a diagnostic. Delete the arm when every case has one, and write one arm per missing case otherwise. Arms that pass the whole value on and switches over several closed values at once stay silent.

Taraz recognizes renamed ad hoc union members and generic cases. Repeated reads of a generated member count as one value only when they refer to the same receiver.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
{0} over `{1}` hides the next case, {2}
```
